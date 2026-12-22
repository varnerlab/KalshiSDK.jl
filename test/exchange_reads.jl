@testset "Transfer and settlement units" begin

    # A transfer write and the corresponding history row use different units -
    port = free_port();
    exchange, seen = mcp_exchange(port) do method, target

        # The balance lookup follows a successful transfer -
        if method == "POST"
            return (200, """{"transfer_id":"T1"}""");
        elseif occursin("settlements", target)
            return (200, """{"settlements":[{"fee_cost":"0.3400","revenue":1025,"revenue_dollars":"10.2500",
                "value":56,"value_dollars":"0.5670"}]}""");
        elseif occursin("transfers", target)
            return (200, """{"transfers":[{"transfer_id":"T1","amount":"10.2500"}]}""");
        end
        return (200, """{"subaccount_balances":[]}""");
    end

    # Test what the assistant learns from both the tool catalog and the results -
    try
        server = mcp_server(port);
        arguments = mcp_arguments((from_instance = 0, to_instance = 3, amount_dollars = 10.25));
        failed, transfer = mcp_call(server, "transfer_between_instances", arguments);
        @test !failed
        @test JSON.parse(first(seen)[3])["amount"] == 102500  # centicents in the request
        failed, history = mcp_call(server, "get_transfers");
        @test !failed
        @test only(history["transfers"])["amount"] == "10.2500"
        @test occursin("amount field is in dollars", server.tools["get_transfers"].description)

        # Legacy revenue and value can omit fractional cents -
        failed, result = mcp_call(server, "get_settlements");
        @test !failed
        settlement = only(result["settlements"]);
        @test settlement["fee_cost"] == "0.3400"
        @test settlement["revenue"] == 1025 && settlement["revenue_dollars"] == "10.2500"
        @test settlement["value"] == 56 && settlement["value_dollars"] == "0.5670"
        description = server.tools["get_settlements"].description;
        @test occursin(r"fee_cost[^.]*in dollars", description)
        @test occursin("revenue is in cents", description)
        @test occursin("value per YES contract", description)
    finally
        close(exchange);
    end
end

@testset "Trade and fill direction across formats" begin

    # Provide both directions with current fields only, legacy fields only and both formats -
    for (key, prefix, endpoint) ∈ (("fills", "", "GetFills"), ("trades", "taker_", "GetTrades"))

        # A sale of NO has YES exposure. Keep the original legacy fields independently -
        records = Dict{String,Any}[];
        for format ∈ (:current, :legacy, :both), (outcome, book) ∈ (("yes", "bid"), ("no", "ask"))

            # Current records may omit every legacy field -
            row = Dict{String,Any}("trade_id" => "$(format)-$(outcome)");
            if format != :legacy
                row[prefix * "outcome_side"] = outcome;
                row[prefix * "book_side"] = book;
            end

            # Public trades and private fills have distinct legacy formats -
            if format != :current && key == "trades"
                row["taker_side"] = outcome;
            elseif format != :current
                row["action"] = "sell";
                row["side"] = outcome == "yes" ? "no" : "yes";
            end
            push!(records, row);
        end

        # Check the SDK dispatcher for both live and historical endpoints -
        body = JSON.json(Dict(key => records));
        port = free_port();
        exchange, seen = mcp_exchange(port, 200, body);
        try
            server = mcp_server(port);
            tool = "get_" * key;
            outcome_field = prefix * "outcome_side";
            book_field = prefix * "book_side";
            @test occursin(outcome_field, server.tools[tool].description)
            @test occursin(book_field, server.tools[tool].description)
            failed, result = mcp_call(server, tool);
            @test !failed
            rows = result[key];
            @test [r[outcome_field] for r ∈ rows] == repeat(["yes", "no"], 3)
            @test [r[book_field] for r ∈ rows] == repeat(["bid", "ask"], 3)
            @test isnothing(rows[1][prefix * "side"])

            # Exposure alone cannot reveal the original verb -
            if key == "fills"
                @test isnothing(rows[1]["action"])
                @test rows[3]["action"] == "sell" && rows[3]["side"] == "no"
            end

            # Both CSV handlers use the same normalized columns in the same input order -
            for name ∈ (endpoint, endpoint * "Historical")
                failed, download = mcp_call(server, "download_data", mcp_arguments((endpoint = name,)));
                @test !failed
                lines = readlines(download["file"]);
                @test endswith(first(lines), outcome_field * "," * book_field)
                @test all(line -> endswith(line, "yes,bid"), lines[2:2:end]) # odd data rows follow the header
                @test all(line -> endswith(line, "no,ask"), lines[3:2:end])
            end
        finally
            close(exchange);
        end
    end
end

@testset "MCP block continuation stays on the original page" begin

    # Each new HTTP request inserts a new head row and changes the exchange cursor -
    for (tool, key, field) ∈ (("get_orders", "orders", "order_id"), ("get_trades", "trades", "trade_id"),
        ("read_endpoint", "rows", "order_id"))
        port = free_port();
        calls = Ref(0);
        exchange, seen = mcp_exchange(port) do method, target

            # Shift the next page of 400 identifiers by one each time -
            offset = calls[];
            calls[] += 1;
            records = [Dict(field => "ID$(i + offset)") for i ∈ 400:-1:1];
            collection = tool == "get_trades" ? "trades" : "orders";
            return (200, JSON.json(Dict(collection => records, "cursor" => "page-$(offset)")));
        end

        # Interleave two queries, then consume all blocks of the first page -
        try
            server = mcp_server(port);
            arguments = tool == "read_endpoint" ? mcp_arguments((endpoint = "GetOrders",)) : Dict{String,Any}();
            failed, result = mcp_call(server, tool, arguments);
            @test !failed && result["truncated"]
            first_token = result["continuation_token"];
            failed, fresh = mcp_call(server, tool, copy(arguments));
            @test first(fresh[key])[field] == "ID401"
            ids = String[];
            while true

                # Only the last block holds the cursor for the original response -
                append!(ids, [row[field] for row ∈ result[key]]);
                if !result["truncated"]
                    @test result["next_cursor"] == "page-0"
                    break;
                end
                @test !haskey(result, "next_cursor")
                arguments["continuation_token"] = result["continuation_token"];
                failed, result = mcp_call(server, tool, arguments);
                @test !failed
            end
            @test ids == ["ID$(i)" for i ∈ 400:-1:1]
            @test length(seen) == 2

            # A consumed token or a row offset without a token must never trigger a new GET -
            arguments["continuation_token"] = first_token;
            failed, message = mcp_call(server, tool, arguments);
            @test failed && occursin("Restart", message)
            delete!(arguments, "continuation_token");
            arguments["first_row"] = 2;
            failed, message = mcp_call(server, tool, arguments);
            @test failed && occursin("Restart", message)
            @test length(seen) == 2

            # New queries evict the oldest pending page. Its token must fail without a network request -
            if tool == "get_orders"
                for _ ∈ 1:KalshiMCP.MAX_PENDING_PAGES
                    mcp_call(server, tool);
                end
                @test length(server.configuration["pending_pages"]) == KalshiMCP.MAX_PENDING_PAGES
                expired = mcp_arguments((continuation_token = fresh["continuation_token"],));
                failed, message = mcp_call(server, tool, expired);
                @test failed && occursin("Restart", message)
                @test length(seen) == 2 + KalshiMCP.MAX_PENDING_PAGES
            end
        finally
            close(exchange);
        end
    end
end
