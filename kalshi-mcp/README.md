# The Kalshi Server
This folder holds a [Model Context Protocol (MCP)](https://modelcontextprotocol.io) server that connects an AI assistant, either the [Claude Code command-line tool](https://code.claude.com/docs/en/overview) or the [Codex command-line tool](https://developers.openai.com/codex/cli), to your [Kalshi](https://kalshi.com) account. With the server connected, you ask the assistant in plain English to download market data, to read your account, to place and cancel orders, and to move money between exchange instances. The server calls Kalshi through the KalshiSDK package of this repository.

___

## Setup
1. __Add your credentials.__ Follow the [Credentials section of the repository README](../README.md#credentials) to copy `conf/Configuration-template.toml` to `conf/Configuration.toml`, and fill in the `base_url`, `key_id`, and `private_key_path` entries. Start your assistant after you save the file, because the server reads the file when it starts.
2. __Install the packages.__ Open a terminal in the repository folder, the folder above this one, and run `julia --project=. -e 'using Pkg; Pkg.instantiate()'` once, so that the server starts without a download.
3. __Install an assistant.__ Install the Claude Code or the Codex command-line tool. Claude Code needs a Claude plan or a Claude Console account. Codex needs a ChatGPT plan or an OpenAI API key.

Open a terminal in the repository folder, and start your assistant:

* __Claude Code:__ Run `claude`. Claude Code finds the `kalshi` server in the repository's `.mcp.json` file and asks whether to use it. Choose __Use this MCP server__, and type `/mcp` to check that the server is connected.
* __Codex:__ Run `codex`. If Codex asks whether to trust the repository folder, answer yes, so that Codex reads the repository's `.codex/config.toml` file. Type `/mcp` to check that the server is connected.

Then ask the assistant a question, e.g., "Which Kalshi exchange are you connected to, and what is my balance?"

___

## Demo and Production
The server connects to the exchange that the `base_url` entry of your credentials file names. The demo exchange, `https://external-api.demo.kalshi.co`, trades mock funds. The production exchange, `https://external-api.kalshi.com`, trades real money. The tools are the same on both exchanges.

To use another account, set the environment variable `KALSHI_CONFIGURATION` to the path of its credentials file before you start the assistant, e.g., `KALSHI_CONFIGURATION=~/.kalshi/production.toml claude`. The server reads the `[Credentials]` table of the file. To read another table, also set `KALSHI_SECTION` to the name of that table.

The `get_connection` tool tells the assistant which exchange the server is on, whether the exchange accepts your API key, and your balance. The assistant is told to call the `get_connection` tool before the first order or transfer of a conversation.

The server protects your credentials in three ways:

* The server signs each request with your private key, so it sends requests only to the two Kalshi hosts. It refuses a credentials file whose `base_url` is any other address.
* The server never sends your key id or the path of your private key to the assistant. It replaces both with placeholders in every result and every error message.
* When you ask the assistant to create a new API key with the `GenerateApiKey` endpoint, Kalshi returns the new private key once. The server saves that private key to a file in `~/.kalshi`, which only you can read, and shows the assistant the path of the file in place of the key. To save new keys in another folder, set `KALSHI_MCP_KEYS` to that folder.

___

## The Tools
The server offers 26 tools.

| Area | Tools | What they do |
|---|---|---|
| Connection | `get_connection` | Tells which exchange the server is on, and whether the exchange accepts your API key. |
| Market data | `search_markets`, `get_market`, `get_orderbook`, `get_trades`, `get_candlesticks`, `search_events`, `get_event`, `search_series` | Read markets, order books, trades, price histories, events, and series. |
| Account | `get_balance`, `get_positions`, `get_orders`, `get_order`, `get_fills`, `get_settlements` | Read your balance, positions, orders, fills, and settlements. |
| Orders | `submit_order`, `cancel_order`, `amend_order`, `decrease_order` | Place a limit or market order, cancel an order, change its price and size, or reduce its size. |
| Money | `transfer_between_instances`, `get_transfers` | Move money between exchange instances, and list the transfers you have made. |
| Download | `download_data` | Saves the whole table of any endpoint that reads to a CSV file. |
| Every endpoint | `list_endpoints`, `describe_endpoint`, `read_endpoint`, `write_endpoint` | Find, describe, and call any of the 147 endpoints of the Kalshi API. |

### Every endpoint
The tools named for a task cover the common jobs. The other endpoints of the Kalshi API are reached in three steps: the `list_endpoints` tool finds an endpoint by its area or by a word, the `describe_endpoint` tool lists its arguments, and the `read_endpoint` or `write_endpoint` tool calls it. The server reads the list of endpoints from the KalshiSDK package when it starts, so an endpoint that is added to the package is offered by the server with no change to the server.

The `read_endpoint` tool refuses an endpoint that writes, and the `write_endpoint` tool refuses an endpoint that reads. Claude Code and Codex ask you to approve a tool call by the name of the tool, so you can let the assistant use the `read_endpoint` tool freely and still be asked before each call of the `write_endpoint` tool.

### Long results
A long table comes back in blocks of up to 300 rows. For a truncated exchange result, repeat the same query with its `continuation_token`. The token selects the next block of the original response. The server keeps up to eight unfinished pages. If a token expires, discard the partial page and restart the query. For the static `list_endpoints` catalog, use `next_first_row` as `first_row`.

Only the last block of an exchange page can include `next_cursor`. Pass it as `cursor` to start a new page and omit `continuation_token` and `first_row`.

To get a whole table at once, ask the assistant to download it. The `download_data` tool saves a CSV in `kalshi-mcp/downloads/` and previews the first five rows. It reads up to 100 pages by default. Check `complete` before treating the file as the full result. To save the files in another folder, set `KALSHI_MCP_DOWNLOADS` to that folder. Git ignores the `kalshi-mcp/downloads/` folder.

___

## Orders and Transfers
Claude Code and Codex ask you to approve each tool call before it is sent. Read the arguments of a `submit_order`, `cancel_order`, `amend_order`, `decrease_order`, `transfer_between_instances`, or `write_endpoint` call before you approve it: on the production exchange, these calls trade and move real money.

After an accepted single-order write, `receipt` contains the exchange response and `order` contains the latest read, if available. The server makes up to three reads, half a second apart. It checks an amendment against the price and total count, a decrease against the remaining quantity, and a cancellation against the order status. If the read still fails or disagrees, the result keeps the receipt and reports `sent=true`, `verified=false` and a reason. Check the order again before taking further action.

A network failure, timeout, HTTP 408 or 5xx can leave the outcome unknown. REST responses have a 30-second timeout by default. Set `readtimeout` to a positive whole number of seconds in the credentials section to change it. The server reports `OUTCOME UNKNOWN` and the relevant identifier for an order or transfer tool.

For orders, check `get_orders` and `get_fills` using the market, subaccount and available identifiers. For transfers, compare `get_transfers` with the balances. Allow for delayed reads and resubmit only after establishing that the first attempt had no effect. Reusing a client order ID can create another order after the first fills, expires or is canceled.

### Exchange instances
Kalshi runs its markets on several exchange instances, numbered from `0`. A market trades on one instance, and an order on that market needs funds on that instance. An order without them fails with the error `insufficient_shard_balance`.

The `search_markets` and `get_market` tools show the instance of a market in the `exchange_index` column. Supply `ticker` or a nonnegative `exchange_index` to `cancel_order` and `decrease_order` so the request reaches the right instance. The `get_balance` tool shows your balance on each instance. The `transfer_between_instances` tool moves an amount in dollars from one instance to another.

___

## Tests
Run `julia --project=. -e 'using Pkg; Pkg.test()'` from the repository root. The server tests in `test/mcp.jl`, `test/order_writes.jl` and `test/exchange_reads.jl` use local servers in place of the exchange.

___

## Disclaimer and Risks
__This content is offered solely for training and informational purposes__. No offer or solicitation to buy or sell event contracts or any investment or trading advice or strategy is made, given, or endorsed by the authors.

__Trading involves risk__. Carefully review your financial situation before trading event contracts. An AI assistant can misread a request, so check each order and each transfer before you approve it.

__You are fully responsible for any trading decisions you make__. Such decisions should be based solely on evaluating your financial circumstances, trading objectives, risk tolerance, and liquidity needs.
