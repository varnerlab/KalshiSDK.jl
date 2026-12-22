# =============================================================================
# Kalshi MCP server: how every tool calls Kalshi
# =============================================================================
# A tool that reads calls _read_table(...), which returns one block of the table
# of an endpoint. A tool that reads one endpoint and takes the fields of the
# endpoint as its arguments calls _endpoint_read(...), and gets its input schema
# from _endpoint_tool(...). A tool that writes calls _send_write(...), which
# tells a refusal of the exchange from a request whose outcome is unknown.
# =============================================================================

# --- PRIVATE METHODS BELOW HERE ------------------------------------------------------------------------------- #
# A handler for api(...) that returns the body of the response as it is, in place of a table -
function _body_handler(model::Type, response::String)::String

    return response;
end

# Each server keeps up to eight unfinished pages. Tokens advance one block at a time -
const MAX_PENDING_PAGES = 8;

function _page_block(fetch::Function, configuration, model, key, arguments)

    # Bind the continuation to this server, result type, filters and exchange cursor -
    pages = configuration["pending_pages"];
    query = (key, KalshiSDK.url(_client(configuration), model));
    token = _text_argument(arguments, "continuation_token");
    first_row = _first_row_argument(arguments);
    restart = "Restart this page without first_row or continuation_token.";

    # Only the first block may contact the exchange -
    if isnothing(token)

        # Applying an old offset to a fresh response would skip or duplicate rows -
        if first_row != 1
            throw(ArgumentError("A later block requires its continuation_token. $(restart)"));
        end
        page = fetch();
    else

        # Check the token before consuming it so a mistyped query does not discard a page -
        index = findfirst(item -> item.token == token, pages);
        if isnothing(index) || pages[index].query != query
            throw(ArgumentError("This continuation is unavailable for this query. $(restart)"));
        end

        # The token alone selects the next block. An explicit row must agree -
        pending = pages[index];
        if haskey(arguments, "first_row") && first_row != pending.first_row
            throw(ArgumentError("This continuation starts at row $(pending.first_row). $(restart)"));
        end
        first_row = pending.first_row;
        page = pending.page;
        deleteat!(pages, index);
    end

    # Rows, cursor and any accompanying event data all come from the same response -
    result = _block(page.rows, key, first_row; cursor = page.cursor);
    merge!(result, page.extra);
    if result["truncated"]

        # Limit memory by evicting the least recently used page -
        if length(pages) >= MAX_PENDING_PAGES
            popfirst!(pages);
        end
        next_token = _new_identifier();
        push!(pages, (token = next_token, query = query, first_row = result["next_first_row"], page = page));
        result["continuation_token"] = next_token;
        result["advice"] = "Repeat this query with the returned continuation_token. Omit first_row or set it " *
            "to next_first_row. If the page is unavailable, restart from the first block.";
    elseif haskey(result, "next_cursor")

        # Exchange cursors select a new page, so neither continuation argument applies -
        field = key == "rows" ? "arguments.cursor" : "cursor";
        result["advice"] = "Set $(field) to next_cursor and keep the same filters. " *
            "Omit first_row and continuation_token for the new page.";
    end
    return result;
end

# Fetch at most one exchange page, retaining the original cursor until its last block -
function _read_table(configuration::AbstractDict, model::KalshiSDK.AbstractKalshiEndpointModel, key::String,
    arguments::AbstractDict)::Dict{String,Any}

    # Defer the GET until the server knows this is a new page -
    return _page_block(configuration, model, key, arguments) do

        # The SDK attaches the next exchange cursor to the table metadata -
        df = KalshiSDK.api(_client(configuration), model; max_pages = 1);
        return (rows = _rows(df), cursor = DataFrames.metadata(df, "next_cursor", nothing), extra = Dict{String,Any}());
    end
end

# Distinguish a definite refusal from an unanswered write or an uncertain exchange response -
function _is_outcome_unknown(exception)::Bool

    if (isa(exception, KalshiSDK.KalshiError) == true)
        return exception.status == 408 || exception.status >= 500 || KalshiSDK._unknown_order_code(exception.code);
    end
    if (isa(exception, ArgumentError) == true)
        return occursin("we could not reach the exchange", exception.msg);
    end
    return true; # any other failure happened after the request was sent
end

# The error of a write whose outcome is unknown. The message tells the language model not to send the request
# again before it has checked, and how to check -
function _outcome_unknown_error(exception, what::String, check::String)::ArgumentError

    # Order reads can lag a matching-engine update, even when an order filled immediately -
    guidance = what in ("order", "amend", "decrease", "cancel") ?
        "Reconcile orders and fills with get_orders and get_fills. Allow for delayed reads. " : "";
    reason = sprint(showerror, exception);
    return ArgumentError("OUTCOME UNKNOWN. The exchange may have processed the $(what). $(check) " *
        guidance * "Only resubmit after establishing that the first attempt had no effect. Reason: $(reason)");
end

# Send the request of a write endpoint, and return the answer of the exchange as a dictionary. A write whose
# answer has no body returns acknowledged = true. A write that fails with an unknown outcome throws the error of
# _outcome_unknown_error(...) -
function _send_write(configuration::AbstractDict, model::KalshiSDK.AbstractKalshiEndpointModel, what::String,
    check::String)::Dict{String,Any}

    client = _client(configuration);
    body = "";
    try
        body = KalshiSDK.api(client, model; handler = _body_handler);
    catch exception
        if (_is_outcome_unknown(exception) == true)
            throw(_outcome_unknown_error(exception, what, check));
        end
        rethrow();
    end

    # the exchange accepted the request. An answer with no body, or with a body that is not a JSON object, is
    # still an acceptance -
    answer = Dict{String,Any}();
    if (isempty(strip(body)) == true)
        answer["acknowledged"] = true;
        return answer;
    end
    parsed = nothing;
    try
        parsed = JSON.parse(body);
    catch
        answer["acknowledged"] = true;
        answer["body"] = body;
        return answer;
    end
    if (isa(parsed, AbstractDict) == true)
        return Dict{String,Any}(parsed);
    end
    answer["response"] = parsed;
    return answer;
end

# Strip server-only fields before validating the request against the endpoint schema -
function _endpoint_fields(arguments)

    # Keep the API cursor, which selects a different exchange page -
    return Dict{String,Any}(name => value for (name, value) ∈ arguments
        if name ∉ ("first_row", "continuation_token"));
end

# Supply defaults for endpoint arguments that the call leaves out -
function _endpoint_read(arguments::AbstractDict, configuration::AbstractDict, endpoint::String, key::String;
    defaults::Dict{String,Any} = Dict{String,Any}())::Dict{String,Any}

    entry = _find_endpoint(configuration, endpoint);

    # Keep the MCP continuation fields out of the exchange request -
    fields = _endpoint_fields(arguments);
    for (name, value) ∈ defaults
        if (_is_given(fields, name) == false)
            fields[name] = value;
        end
    end

    model = _endpoint_model(entry, fields);
    return _read_table(configuration, model, key, arguments);
end

# Build a tool that reads one endpoint. The input schema of the tool lists the fields of the endpoint, with the
# descriptions from the SDK, and the continuation arguments -
function _endpoint_tool(endpoints::AbstractDict, name::String, description::String, endpoint::String,
    handler::Function)::MyMCPToolModel

    (properties, required) = _endpoint_properties(endpoints[endpoint]);
    _add_page_properties!(properties);
    return build(MyMCPToolModel, (name = name, description = description,
        inputschema = _input_schema(properties, required), handler = handler));
end
# --- PRIVATE METHODS ABOVE HERE ------------------------------------------------------------------------------- #
