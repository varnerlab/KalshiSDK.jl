# =============================================================================
# Kalshi MCP server: the tools that submit, cancel, amend, and decrease an order
# =============================================================================
# The handlers of submit_order, cancel_order, amend_order, and decrease_order,
# followed by _add_orders_tools!(...), which lists each tool's name,
# description, input schema, and handler.
#
# Each tool works in the same four steps:
#
#   1. check the arguments, and build the order with the SDK. An error in this
#      step means that nothing was sent,
#   2. send the request with the verb of the SDK: submit(...), cancel(...),
#      amend(...), or decrease(...),
#   3. keep the receipt, the few fields of the order that the answer of the
#      exchange holds, and
#   4. read the order back from the exchange, so the result holds the whole
#      order with its status.
#
# The result tells the receipt from the order that was read back. When the
# exchange accepted the request and the read of step 4 fails, the result still
# says that the request was sent, so the language model does not send it again.
# =============================================================================

# --- PRIVATE METHODS BELOW HERE ------------------------------------------------------------------------------- #
# Retain all receipt fields, including ts_ms and reduced_by, without adding request defaults -
function _receipt(order::KalshiSDK.Order)::Dict{String,Any}

    # Keep the numeric counts that callers of the order tools already receive -
    receipt = copy(order.receipt);
    for field ∈ (:fill_count, :remaining_count, :reduced_by)

        # The V2 exchange represents contract counts as decimal strings -
        name = string(field);
        if get(receipt, name, nothing) isa AbstractString
            receipt[name] = tryparse(Float64, receipt[name]);
        end
    end
    return receipt;
end

# Return a reason to keep reading, or nothing when the observed order confirms the write -
function _readback_problem(row, receipt, order_id; operation, amendment, reduce_to)

    # A successful read can still show another order or an earlier version -
    if row.order_id != order_id || get(receipt, "order_id", order_id) != order_id
        return "The order identifiers disagree.";
    end

    # Compare the exchange timestamps in milliseconds when both records carry them -
    written = get(receipt, "ts_ms", nothing);
    updated = ismissing(row.last_update_time) ? nothing :
        round(Int64, Dates.datetime2unix(row.last_update_time) * 1000); # seconds to milliseconds
    if written isa Real && !isnothing(updated) && updated < written
        return "The order predates the write receipt.";
    end

    # Cancellation requires a terminal cancellation status -
    if operation == :cancel
        return isequal(row.status, "canceled") ? nothing : "The order still reads as $(row.status).";
    elseif operation == :submit
        return nothing;
    end

    # A compact decrease receipt normally supplies the new resting quantity -
    remaining = row.remaining_count;
    expected = get(receipt, "remaining_count", nothing);
    if ismissing(remaining)
        return "The read omitted the remaining count.";
    end

    # Amend prices use the YES book. The new total includes every fill, including earlier ones -
    if operation == :amend

        # Compare the side and price on the same book even when the caller named NO -
        if !isequal(row.ticker, amendment.ticker) || !isequal(row.book_side, amendment.book_side) ||
            ismissing(row.yes_price) || !isapprox(row.yes_price, amendment.price; atol = 1e-8)
            return "The market, direction or price does not match the amendment.";
        end

        # The receipt's fill_count counts new fills only. The GET reports cumulative fills -
        if ismissing(row.fill_count) || !isapprox(row.fill_count + remaining, amendment.count; atol = 1e-8)
            return "The filled and remaining contracts do not add up to the amended count.";
        end

        # A later fill may lower the remaining count but cannot increase it -
        if (expected isa Real && remaining > expected + 1e-8) ||
            row.fill_count < something(get(receipt, "fill_count", nothing), 0) - 1e-8
            return "The counts do not yet reflect the amendment receipt.";
        end
        return nothing;
    end

    # A relative decrease without a post-write quantity has no verifiable target -
    if isnothing(expected)
        expected = reduce_to;
    end

    # Reject a missing or conflicting post-write quantity -
    if !(expected isa Real) || (!isnothing(reduce_to) && !isapprox(expected, reduce_to; atol = 1e-8))
        return "The decrease receipt does not establish a consistent remaining count.";
    end

    # An unchanged post-write count confirms the decrease directly -
    if isapprox(remaining, expected; atol = 1e-8)
        return nothing;
    end

    # A later, smaller quantity needs a newer timestamp and enough fills to explain the difference -
    if remaining < expected && written isa Real && !isnothing(updated) && updated > written &&
        !ismissing(row.fill_count) && row.fill_count + 1e-8 >= expected - remaining &&
        !ismissing(row.status) && row.status in ("resting", "executed")
        return nothing;
    end
    return "The read shows $(remaining) contracts remaining. The decrease indicated $(expected).";
end

# Read the accepted order up to three times. Only the GET can be repeated -
function _add_readback!(result::Dict{String,Any}, configuration::AbstractDict, order_id::String;
    operation::Symbol = :submit, amendment = nothing, reduce_to = nothing)::Nothing

    # Preserve the successful write even if the exchange has no readable order yet -
    result["order"] = nothing;
    result["verified"] = false;
    if isempty(order_id)
        result["note"] = "The receipt has no order ID. Check get_orders. Do not repeat the write.";
        return nothing;
    end

    # Wait between attempts to allow the read service to catch up -
    client = _client(configuration);
    model = KalshiSDK.build(KalshiSDK.MyKalshiGetOrderEndpointModel, (order_id = order_id,));
    reason = "";
    for attempt ∈ 1:3

        # Start the first read immediately -
        if attempt > 1
            sleep(get(configuration, "readback_wait", 0.5));
        end

        # Empty, stale and temporarily absent orders can become visible on the next read -
        try
            table = KalshiSDK.api(client, model);
            if isempty(table)
                reason = "The read returned no order.";
                continue;
            end

            # Keep the latest observation separate from the receipt -
            result["order"] = first(_rows(table));
            reason = _readback_problem(table[1, :], result["receipt"], order_id;
                operation = operation, amendment = amendment, reduce_to = reduce_to);
            if isnothing(reason)
                result["verified"] = true;
                return nothing;
            end
        catch exception

            # Other read errors cannot be resolved by waiting for replication -
            reason = sprint(showerror, exception);
            if !(exception isa KalshiSDK.KalshiError && exception.status == 404)
                break;
            end
        end
    end

    # Make a failed verification distinct from a failed write -
    result["note"] = "The exchange accepted the request. $(reason) Check get_order and get_fills, " *
        "and do not send the request again.";
    return nothing;
end

# Format an optional price of an exit trigger as Kalshi reads it: dollars as text with four decimal places -
function _trigger_price(arguments::AbstractDict, name::String)::Union{Nothing,String}

    price = _number_argument(arguments, name);
    if (isnothing(price) == true)
        return nothing;
    end
    if (price >= 1.0)
        throw(ArgumentError("the $(name) must be a price in dollars between 0 and 1"));
    end
    return KalshiSDK._fixed_point_dollars(price);
end

# submit_order: place one limit order or one market order -
function _submit_order(arguments::AbstractDict, configuration::AbstractDict)::Dict{String,Any}

    _check_argument_names(arguments, ["ticker", "action", "side", "count", "price", "order_type", "time_in_force",
        "post_only", "reduce_only", "client_order_id", "subaccount", "take_profit_price", "stop_loss_price", "exchange_index"]);

    # read the arguments -
    ticker = _text_argument(arguments, "ticker"; required = true);
    action = _choice_argument(arguments, "action", ["buy", "sell"]; required = true);
    side = _choice_argument(arguments, "side", ["yes", "no"]; required = true);
    count = _number_argument(arguments, "count"; required = true);
    price = _number_argument(arguments, "price"; required = true);
    order_type = _choice_argument(arguments, "order_type", ["limit", "market"]; default = "limit");
    time_in_force = _text_argument(arguments, "time_in_force");
    post_only = _boolean_argument(arguments, "post_only");
    reduce_only = _boolean_argument(arguments, "reduce_only");
    client_order_id = _text_argument(arguments, "client_order_id");
    subaccount = _integer_argument(arguments, "subaccount", 0, typemax(Int64));
    exchange_index = _integer_argument(arguments, "exchange_index", -1, typemax(Int64));
    take_profit_price = _trigger_price(arguments, "take_profit_price");
    stop_loss_price = _trigger_price(arguments, "stop_loss_price");

    # Generate the identifier before submission so a lost response can be reconciled -
    if (isnothing(client_order_id) == true)
        client_order_id = _new_identifier();
    end

    # the data of the order: the required fields, and each optional field that the call gave -
    keys_given = Symbol[:ticker, :action, :side, :count, :price, :client_order_id];
    values_given = Any[ticker, action, side, count, price, client_order_id];
    if (isnothing(time_in_force) == false)
        push!(keys_given, :time_in_force);
        push!(values_given, time_in_force);
    end
    if (isnothing(reduce_only) == false)
        push!(keys_given, :reduce_only);
        push!(values_given, reduce_only);
    end
    if (isnothing(post_only) == false)
        if (order_type == "market")
            throw(ArgumentError("a market order cannot be post_only: it never rests on the book. Leave out post_only, " *
                "or send a limit order."));
        end
        push!(keys_given, :post_only);
        push!(values_given, post_only);
    end
    data = NamedTuple{Tuple(keys_given)}(Tuple(values_given));

    # build the order. The build method of the SDK checks every value, so an error here means that nothing was sent -
    order = nothing;
    if (order_type == "market")
        order = KalshiSDK.build(KalshiSDK.MyKalshiMarketOrderModel, data);
    else
        order = KalshiSDK.build(KalshiSDK.MyKalshiLimitOrderModel, data);
    end

    # the exit trigger: a take-profit price, a stop-loss price, or both -
    exit_trigger = nothing;
    if (isnothing(take_profit_price) == false || isnothing(stop_loss_price) == false)
        exit_trigger = Dict{String,Any}();
        if (isnothing(take_profit_price) == false)
            exit_trigger["take_profit_price"] = take_profit_price;
        end
        if (isnothing(stop_loss_price) == false)
            exit_trigger["stop_loss_price"] = stop_loss_price;
        end
    end

    # send the order -
    client = _client(configuration);
    placed = nothing;
    try
        placed = KalshiSDK.submit(client, order; subaccount = subaccount,
            exchange_index = exchange_index, exit_trigger = exit_trigger);
    catch exception
        if (_is_outcome_unknown(exception) == true)
            throw(_outcome_unknown_error(exception, "order",
                "Call get_orders for ticker $(ticker) and look for client_order_id $(client_order_id). " *
                "Reusing the ID cannot prevent a duplicate once the original closes."));
        end
        rethrow();
    end

    # the receipt, and the order as the exchange now shows it -
    result = Dict{String,Any}();
    result["sent"] = true;
    result["exchange"] = configuration["exchange"];
    result["client_order_id"] = client_order_id;
    result["receipt"] = _receipt(placed);
    _add_readback!(result, configuration, placed.order_id);
    return result;
end

# cancel_order: cancel one resting order -
function _cancel_order(arguments::AbstractDict, configuration::AbstractDict)::Dict{String,Any}

    _check_argument_names(arguments, ["order_id", "ticker", "subaccount", "exchange_index"]);
    order_id = _text_argument(arguments, "order_id"; required = true);
    ticker = _text_argument(arguments, "ticker");
    subaccount = _integer_argument(arguments, "subaccount", 0, typemax(Int64));
    exchange_index = _integer_argument(arguments, "exchange_index", -1, typemax(Int64));

    # send the cancel -
    client = _client(configuration);
    canceled = nothing;
    try
        canceled = KalshiSDK.cancel(client, order_id; market_ticker = ticker, subaccount = subaccount, exchange_index = exchange_index);
    catch exception
        if (_is_outcome_unknown(exception) == true)
            throw(_outcome_unknown_error(exception, "cancel", "Call get_order with order_id = \"$(order_id)\", and " *
                "read its status."));
        end
        rethrow();
    end

    # the receipt, and the order as the exchange now shows it -
    result = Dict{String,Any}();
    result["sent"] = true;
    result["exchange"] = configuration["exchange"];
    result["receipt"] = _receipt(canceled);
    _add_readback!(result, configuration, order_id; operation = :cancel);
    return result;
end

# amend_order: change the price and the size of one resting order -
function _amend_order(arguments::AbstractDict, configuration::AbstractDict)::Dict{String,Any}

    _check_argument_names(arguments, ["order_id", "ticker", "action", "side", "price", "count", "subaccount", "exchange_index"]);
    order_id = _text_argument(arguments, "order_id"; required = true);
    ticker = _text_argument(arguments, "ticker"; required = true);
    action = _choice_argument(arguments, "action", ["buy", "sell"]; required = true);
    side = _choice_argument(arguments, "side", ["yes", "no"]; required = true);
    price = _number_argument(arguments, "price"; required = true);
    count = _number_argument(arguments, "count"; required = true);
    subaccount = _integer_argument(arguments, "subaccount", 0, typemax(Int64));
    exchange_index = _integer_argument(arguments, "exchange_index", -1, typemax(Int64));

    # send the amend. The SDK checks the price and the count before it sends anything -
    client = _client(configuration);
    amended = nothing;
    try
        amended = KalshiSDK.amend(client, order_id; ticker = ticker, action = action, side = side, price = price,
            count = count, subaccount = subaccount, exchange_index = exchange_index);
    catch exception
        if (_is_outcome_unknown(exception) == true)
            throw(_outcome_unknown_error(exception, "amend", "Call get_order with order_id = \"$(order_id)\", and " *
                "read its price and its remaining count."));
        end
        rethrow();
    end

    # Read the requested ID and check it against both the receipt and the order -
    result = Dict{String,Any}();
    result["sent"] = true;
    result["exchange"] = configuration["exchange"];
    result["receipt"] = _receipt(amended);

    # Normalize the requested terms with the same conversion used to place the order -
    book, yes_price = KalshiSDK._book_side_and_price(action, side, price);
    amendment = (ticker = ticker, book_side = book, price = yes_price, count = count);
    _add_readback!(result, configuration, order_id; operation = :amend, amendment = amendment);
    return result;
end

# decrease_order: reduce the remaining size of one resting order -
function _decrease_order(arguments::AbstractDict, configuration::AbstractDict)::Dict{String,Any}

    _check_argument_names(arguments, ["order_id", "reduce_by", "reduce_to", "ticker", "subaccount", "exchange_index"]);
    order_id = _text_argument(arguments, "order_id"; required = true);
    reduce_by = _number_argument(arguments, "reduce_by");
    reduce_to = _number_argument(arguments, "reduce_to");
    ticker = _text_argument(arguments, "ticker");
    subaccount = _integer_argument(arguments, "subaccount", 0, typemax(Int64));
    exchange_index = _integer_argument(arguments, "exchange_index", -1, typemax(Int64));

    # send the decrease. The SDK refuses a call with both or neither of reduce_by and reduce_to before it sends anything -
    client = _client(configuration);
    decreased = nothing;
    try
        decreased = KalshiSDK.decrease(client, order_id; reduce_by = reduce_by, reduce_to = reduce_to,
            market_ticker = ticker, subaccount = subaccount, exchange_index = exchange_index);
    catch exception
        if (_is_outcome_unknown(exception) == true)
            throw(_outcome_unknown_error(exception, "decrease", "Call get_order with order_id = \"$(order_id)\", and " *
                "read its remaining count. A decrease by reduce_by that is sent twice takes the contracts off twice."));
        end
        rethrow();
    end

    # the receipt, and the order as the exchange now shows it -
    result = Dict{String,Any}();
    result["sent"] = true;
    result["exchange"] = configuration["exchange"];
    result["receipt"] = _receipt(decreased);
    _add_readback!(result, configuration, order_id; operation = :decrease, reduce_to = reduce_to);
    return result;
end

# Add the order tools to the list of tools -
function _add_orders_tools!(tools::Array{MyMCPToolModel,1})::Nothing

    subaccount = "The subaccount of the order, when the account has more than one. 0 is the primary account.";

    properties = Dict{String,Any}();
    properties["ticker"] = _property("string", "The ticker of the market, e.g., KXBTCD-26DEC31-T100000.");
    properties["action"] = _property("string", "buy or sell.", allowed = ["buy", "sell"]);
    properties["side"] = _property("string", "Which contract of the market: yes or no.", allowed = ["yes", "no"]);
    properties["count"] = _property("number", "The number of contracts, e.g., 10. Hundredths of a contract are allowed.");
    properties["price"] = _property("number", "The price in dollars for one contract of the side you named, greater " *
        "than 0 and less than 1, e.g., 0.42. For a limit order, the limit price. For a market order, the worst price " *
        "you accept.");
    properties["order_type"] = _property("string", "limit, the default, rests on the book until it fills or is canceled. " *
        "market fills against the book now, up to the price, and never rests.", allowed = ["limit", "market"]);
    properties["time_in_force"] = _property("string", "How long the order lives. A limit order takes " *
        "good_till_canceled (the default), immediate_or_cancel, or fill_or_kill. A market order takes " *
        "immediate_or_cancel (the default) or fill_or_kill.",
        allowed = ["good_till_canceled", "immediate_or_cancel", "fill_or_kill"]);
    properties["post_only"] = _property("boolean", "true refuses a limit order that would fill at once, so the order " *
        "only adds to the book.");
    properties["reduce_only"] = _property("boolean", "true lets the order only reduce a position you hold.");
    properties["client_order_id"] = _property("string", "Your own identifier for the order. Leave it out, and the " *
        "server makes one. Duplicate protection ends when the order closes. Allow for delayed reads and check " *
        "orders and fills. Retry only after establishing that the first attempt had no effect.");
    properties["subaccount"] = _property("integer", subaccount);
    properties["exchange_index"] = _property("integer", "Exchange shard of the order. Omit to route by ticker.");
    properties["take_profit_price"] = _property("number", "Attach a take-profit: the YES price in dollars at which " *
        "the position is closed for a gain.");
    properties["stop_loss_price"] = _property("number", "Attach a stop-loss: the YES price in dollars at which the " *
        "position is closed for a loss.");
    push!(tools, build(MyMCPToolModel, (name = "submit_order",
        description = "Place one order on a Kalshi market. THIS SPENDS MONEY on the production exchange. Call it only " *
            "after the user asks for this order, and say the market, buy or sell, yes or no, the count, and the price " *
            "first. A YES contract pays 1 dollar when the market resolves yes, and a NO contract pays 1 dollar when " *
            "it resolves no. The order needs funds on the exchange instance of its market. Check verified before " *
            "reporting the order status. The receipt can omit the price and status.",
        inputschema = _input_schema(properties, ["ticker", "action", "side", "count", "price"]), handler = _submit_order)));

    properties = Dict{String,Any}();
    properties["order_id"] = _property("string", "The identifier that the exchange gave the order, from submit_order or get_orders.");
    properties["ticker"] = _property("string", "Market for routing. Provide ticker or a nonnegative exchange_index to reach the correct shard.");
    properties["subaccount"] = _property("integer", subaccount);
    properties["exchange_index"] = _property("integer", "Exchange shard of the order. Omit to route by ticker.");
    push!(tools, build(MyMCPToolModel, (name = "cancel_order",
        description = "Cancel one resting order. Call it only after the user asks for it. Supply ticker or " *
            "exchange_index for routing. Check verified before reporting cancellation. To cancel every order, call " *
            "write_endpoint with CancelAllOrders, and only when the user asks for exactly that.",
        inputschema = _input_schema(properties, ["order_id"]), handler = _cancel_order)));

    properties = Dict{String,Any}();
    properties["order_id"] = _property("string", "The identifier that the exchange gave the order.");
    properties["ticker"] = _property("string", "The market of the order.");
    properties["action"] = _property("string", "buy or sell, as the order was placed.", allowed = ["buy", "sell"]);
    properties["side"] = _property("string", "yes or no, as the order was placed.", allowed = ["yes", "no"]);
    properties["price"] = _property("number", "The new price in dollars for one contract of the side you named, " *
        "greater than 0 and less than 1.");
    properties["count"] = _property("number", "The new total number of contracts including those already filled.");
    properties["subaccount"] = _property("integer", subaccount);
    properties["exchange_index"] = _property("integer", "Exchange shard of the order. Omit to route by ticker.");
    push!(tools, build(MyMCPToolModel, (name = "amend_order",
        description = "Change the price and the size of one resting order. Call it only after the user asks for it. " *
            "Both the new price and the new count are required. An amend that raises the size or improves the price " *
            "loses the order's place in the queue. To only lower the size, use decrease_order, which keeps the place.",
        inputschema = _input_schema(properties, ["order_id", "ticker", "action", "side", "price", "count"]),
        handler = _amend_order)));

    properties = Dict{String,Any}();
    properties["order_id"] = _property("string", "The identifier that the exchange gave the order.");
    properties["reduce_by"] = _property("number", "The number of contracts to take off the order. Give this or reduce_to, not both.");
    properties["reduce_to"] = _property("number", "The number of contracts to leave on the order. Give this or reduce_by, not both.");
    properties["ticker"] = _property("string", "Market for routing. Provide ticker or a nonnegative exchange_index to reach the correct shard.");
    properties["subaccount"] = _property("integer", subaccount);
    properties["exchange_index"] = _property("integer", "Exchange shard of the order. Omit to route by ticker.");
    push!(tools, build(MyMCPToolModel, (name = "decrease_order",
        description = "Reduce the remaining size of one resting order, and keep its place in the queue. Call it only " *
            "after the user asks for it. Supply ticker or exchange_index for routing and exactly one of " *
            "reduce_by and reduce_to. To remove the whole order, use " *
            "cancel_order.",
        inputschema = _input_schema(properties, ["order_id"]), handler = _decrease_order)));

    return nothing;
end
# --- PRIVATE METHODS ABOVE HERE ------------------------------------------------------------------------------- #
