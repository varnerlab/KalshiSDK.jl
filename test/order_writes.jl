# Loopback requests exercise the signed SDK and the same server used by the MCP tests -
@testset "V2 batch submission" begin

    # Two orders with distinct identifiers and opposite exposures -
    orders = [build(MyKalshiLimitOrderModel, (ticker = "M$(i)", action = "buy", side = side,
        price = 0.42, count = 5.0, client_order_id = "C$(i)")) for (i, side) ∈ enumerate(("yes", "no"))];
    success = [Dict("order_id" => "O$(i)", "client_order_id" => "C$(i)", "fill_count" => "0.00",
        "remaining_count" => "5.00", "ts_ms" => 123) for i ∈ 1:2];
    refusal = Dict("client_order_id" => "C2", "error" => Dict("code" => "insufficient_balance",
        "message" => "insufficient funds", "details" => "subaccount 7"));
    response = Ref(JSON.json(Dict("orders" => success)));
    port = free_port();
    exchange, seen = mcp_exchange((method, target) -> (201, response[]), port);
    client = local_client(port);

    # Verify the actual wrapper and each serialized entry, including explicit zero -
    try
        for account ∈ (7, 0, nothing)

            # Every successful batch returns one Order per input -
            empty!(seen);
            placed = submit(client, orders; subaccount = account);
            @test placed isa Vector{Order}
            @test [o.order_id for o ∈ placed] == ["O1", "O2"]
            @test [o.ticker for o ∈ placed] == ["M1", "M2"]
            @test [o.book_side for o ∈ placed] == ["bid", "ask"]
            @test all(o -> o.subaccount === account, placed)
            @test only(seen)[1] == "POST"
            body = JSON.parse(only(seen)[3]);
            @test collect(keys(body)) == ["orders"]
            @test length(body["orders"]) == 2

            # Absence is distinct from a null or zero subaccount -
            for entry ∈ body["orders"]
                @test haskey(entry, "subaccount") == !isnothing(account)
                @test get(entry, "subaccount", nothing) === account
            end

            # Low-level callers cannot place an account on the wrapper -
            body["subaccount"] = 7;
            @test_throws ArgumentError build(MyKalshiBatchCreateOrdersEndpointModel, (payload = body,))
        end

        # A timeout may omit its client identifier. Recover it from the input order -
        uncertain = [Dict("error" => Dict("code" => code, "message" => "unknown"))
            for code ∈ ("context_deadline_exceeded", "context_canceled", "service_unavailable", "internal_server_error")];
        rejected = merge(refusal, Dict("client_order_id" => "C1"));
        for first_entry ∈ (success[1], rejected, uncertain...)

            # Mix a successful receipt, a rejection or a timeout with a second rejection -
            empty!(seen);
            response[] = JSON.json(Dict("orders" => [first_entry, refusal]));
            error = try
                submit(client, orders; subaccount = 7);
            catch exception
                exception;
            end
            @test error isa BatchOrderError
            @test length(seen) == 1
            @test length(error.outcomes) == 2
            first_order, second_order = error.outcomes;
            @test first_order.client_order_id == "C1"
            @test second_order.client_order_id == "C2"
            @test second_order.error == refusal["error"]
            @test !second_order.outcome_unknown

            # The successful receipt includes fields beyond the typed Order columns -
            if first_entry === success[1]
                @test first_order.receipt == success[1]
                @test first_order.subaccount == 7
            else
                @test first_order.outcome_unknown == (first_entry !== rejected)
                @test first_order.error == first_entry["error"]
            end
        end
    finally
        close(exchange);
    end
end

@testset "Compact V2 receipts preserve order context" begin

    # Simulate responses without ticker, side, price, account or shard -
    port = free_port();
    exchange, seen = mcp_exchange(port) do method, target

        # The decrease and cancellation also omit the client identifier -
        if method == "DELETE"
            return (200, """{"order_id":"O1","reduced_by":"3.00","ts_ms":126}""");
        elseif occursin("decrease", target)
            return (200, """{"order_id":"O1","remaining_count":"3.00","ts_ms":125}""");
        end
        return (201, """{"order_id":"O1","client_order_id":"C1","fill_count":"0.00","remaining_count":"5.00","ts_ms":123}""");
    end

    # Selling YES normalizes to buying NO on the ask -
    client = local_client(port);
    order = build(MyKalshiLimitOrderModel, (ticker = "M1", action = "sell", side = "yes",
        price = 0.42, count = 5.0, client_order_id = "C1"));
    try
        placed = submit(client, order; subaccount = 7, exchange_index = 3);
        amended = amend(client, placed; price = 0.61, count = 5.0);
        reduced = decrease(client, amended; reduce_to = 3.0);
        canceled = cancel(client, reduced);
        @test length(seen) == 4
        @test JSON.parse(seen[1][3])["subaccount"] == 7
        @test JSON.parse(seen[1][3])["exchange_index"] == 3
        @test endswith(seen[2][2], "/O1/amend?subaccount=7")
        @test JSON.parse(seen[2][3]) == Dict("ticker" => "M1", "price" => "0.3900", "side" => "ask",
            "count" => "5.00", "exchange_index" => 3)
        @test endswith(seen[3][2], "/O1/decrease?subaccount=7")
        @test JSON.parse(seen[3][3]) == Dict("market_ticker" => "M1", "reduce_to" => "3.00", "exchange_index" => 3)
        @test seen[4][1] == "DELETE"
        @test Set(split(last(split(seen[4][2], '?')), '&')) == Set(["market_ticker=M1", "subaccount=7", "exchange_index=3"])

        # The request supplies context only. Never present its terms as a confirmed price or status -
        for result ∈ (placed, amended, reduced, canceled)
            @test result.ticker == "M1" && result.client_order_id == "C1"
            @test result.outcome_side == "no" && result.book_side == "ask"
            @test result.subaccount == 7 && result.exchange_index == 3
            @test ismissing(result.price) && ismissing(result.status) && ismissing(result.initial_count)
            @test !haskey(result.receipt, "ticker")
        end

        # Automatic routing by ticker works even if the exchange omits the shard -
        automatic = submit(client, order; subaccount = 7);
        cancel(client, automatic);
        @test occursin("market_ticker=M1", seen[end][2])
        @test !occursin("exchange_index", seen[end][2])
        @test_throws ArgumentError cancel(client, "O1")
        @test_throws ArgumentError decrease(client, "O1"; reduce_by = 1.0)
        @test_throws ArgumentError cancel(client, "O1"; exchange_index = -1)
        @test_throws ArgumentError build(MyKalshiCancelOrderEndpointModel, (order_id = "O1",))
        @test_throws ArgumentError build(MyKalshiDecreaseOrderEndpointModel,
            (order_id = "O1", payload = Dict{String,Any}("reduce_to" => "3.00")))
        @test length(seen) == 6

        # A bare order ID is sufficient when the caller explicitly selects the exchange -
        cancel(client, "O1"; exchange_index = 3);
        @test endswith(seen[end][2], "/O1?exchange_index=3")
    finally
        close(exchange);
    end
end

@testset "MCP readback verifies the accepted change" begin

    # Each amendment is a NO buy or equivalent YES sale at a YES price of 0.40 -
    for (tool, terms) ∈ [
        ("amend_order", (side = "no", action = "buy", price = 0.60, count = 5)),
        ("amend_order", (side = "yes", action = "sell", price = 0.40, count = 5)),
        ("decrease_order", (reduce_to = 3,)), ("decrease_order", (reduce_by = 2,))]

        # An initial read can show an old price, old size, or the wrong order -
        for scenario ∈ (:stale, :current, :wrong_id, :older_read, :later_fill)
            port = free_port();
            reads = Ref(0);
            exchange, seen = mcp_exchange(port) do method, target

                # A compact receipt reflects three resting contracts at the time of the write -
                if method == "POST"
                    return (200, """{"order_id":"O1","remaining_count":"3.00","ts_ms":1000}""");
                end

                # Advance only after a stale read. A subsequent fill leaves two resting contracts -
                reads[] += 1;
                stale = scenario == :stale || reads[] == 1;
                order_id = scenario == :wrong_id ? "O2" : "O1";
                price = stale ? "0.4200" : "0.4000";
                remaining = stale ? 5 : (scenario == :later_fill ? 2 : 3);
                updated = scenario == :older_read ? "1970-01-01T00:00:00Z" : "1970-01-01T00:00:02Z";
                return (200, JSON.json(Dict("order" => Dict("order_id" => order_id, "ticker" => "M1",
                    "status" => "resting", "book_side" => "ask", "yes_price_dollars" => price,
                    "fill_count_fp" => string(5 - remaining), "remaining_count_fp" => string(remaining),
                    "last_update_time" => updated))));
            end

            # Verify both signed requests and the distinction between accepted and verified -
            try
                arguments = mcp_arguments(merge((order_id = "O1", ticker = "M1", subaccount = 7, exchange_index = 3), terms));
                failed, result = mcp_call(mcp_server(port), tool, arguments);
                @test !failed
                @test result["sent"]
                @test result["receipt"]["remaining_count"] == 3
                @test !haskey(result["receipt"], "ticker")
                @test count(request -> request[1] == "POST", seen) == 1
                @test endswith(seen[1][2], "?subaccount=7")
                @test JSON.parse(seen[1][3])["exchange_index"] == 3

                # Reads stop at the first confirmation, or the third failed check -
                if scenario in (:current, :later_fill)
                    @test result["verified"]
                    @test reads[] == 2
                else
                    @test !result["verified"]
                    @test !isempty(result["note"])
                    @test reads[] == 3
                end
            finally
                close(exchange);
            end
        end
    end
end

@testset "Order writes with no definitive response" begin

    # Exercise each operation with a known order ID or a generated client ID -
    calls = [
        ("submit_order", (ticker = "M1", side = "yes", action = "buy", price = 0.42, count = 1)),
        ("amend_order", (order_id = "O1", ticker = "M1", side = "yes", action = "buy", price = 0.42, count = 1)),
        ("decrease_order", (order_id = "O1", ticker = "M1", reduce_by = 1)),
        ("cancel_order", (order_id = "O1", exchange_index = 3, subaccount = 7))];
    for status ∈ (408, 503, 400, :drop)

        # A dropped response must follow an actual request, including its full JSON body -
        port = free_port();
        seen = Any[];
        if status == :drop
            exchange = mcp_dropping_exchange(port, seen);
        else
            code = status == 400 ? "insufficient_balance" : "context_canceled";
            exchange, seen = mcp_exchange(port, status, JSON.json(Dict("error" => Dict("code" => code))));
        end

        # A rejection must stay distinct from an unknown outcome -
        try
            server = mcp_server(port);
            for (tool, arguments) ∈ calls

                # No retries or speculative readbacks after a failed response -
                empty!(seen);
                failed, message = mcp_call(server, tool, mcp_arguments(arguments));
                @test failed
                @test length(seen) == 1
                @test occursin("OUTCOME UNKNOWN", message) == (status != 400)
                if status != 400

                    # Report the actual generated identifier so the user can reconcile the write -
                    identifier = tool == "submit_order" ? JSON.parse(only(seen)[3])["client_order_id"] : "O1";
                    @test occursin(identifier, message)
                    @test occursin("get_fills", message) && occursin("delayed reads", message)
                    @test occursin("had no effect", message)
                end

                # The cancellation query must name both the exchange and the account -
                if tool == "cancel_order"
                    @test occursin("exchange_index=3", only(seen)[2])
                    @test occursin("subaccount=7", only(seen)[2])
                end
            end
        finally
            close(exchange);
        end
    end
end

@testset "A stalled REST call releases the MCP loop" begin

    # Hold the HTTP response until the client has returned, with a safety deadline for a regression -
    port = free_port();
    release = Ref(false);
    exchange, seen = mcp_exchange(port) do method, target

        # A normal response first warms the request path and tests the successful case -
        if occursin("normal", target)
            return (200, mcp_order_json("normal", "resting"));
        end
        wait_until(() -> release[]; seconds = 8.0);
        return (503, "late");
    end

    # Exercise the same configurable deadline for SDK reads and MCP writes -
    try
        server = mcp_server(port);
        client = server.configuration["client"];
        @test client.readtimeout == 30
        client.readtimeout = 1;
        normal = build(MyKalshiGetOrderEndpointModel, (order_id = "normal",));
        @test only(api(client, normal).order_id) == "normal"
        stalled = build(MyKalshiGetOrderEndpointModel, (order_id = "stall",));
        elapsed = @elapsed @test_throws ArgumentError api(client, stalled)
        @test elapsed < 6

        # Queue a ping behind a cancellation. The mock still holds both stalled requests -
        request = (jsonrpc = "2.0", id = 1, method = "tools/call",
            params = (name = "cancel_order", arguments = (order_id = "O1", ticker = "M1")));
        ping = (jsonrpc = "2.0", id = 2, method = "ping");
        input = IOBuffer(JSON.json(request) * "\n" * JSON.json(ping) * "\n");
        output = IOBuffer();
        elapsed = @elapsed KalshiMCP.serve(server; input = input, output = output);
        @test elapsed < 6
        responses = JSON.parse.(readlines(seekstart(output)));
        message = responses[1]["result"]["content"][1]["text"];
        @test occursin("OUTCOME UNKNOWN", message) && occursin("O1", message)
        @test responses[2]["id"] == 2 && haskey(responses[2], "result")
        @test count(request -> request[1] == "DELETE", seen) == 1
        @test length(seen) == 3

        # Zero would disable the timer and must be rejected before any network activity -
        client.readtimeout = 0;
        @test_throws ArgumentError api(client, normal)
        @test length(seen) == 3
    finally
        release[] = true;
        close(exchange);
    end
end
