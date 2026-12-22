# Trading

Use `submit`, `amend`, `decrease` and `cancel` to manage orders. The separate
`cancelall` verb cancels resting orders and returns a table.

**On production, orders can spend real money.** Develop against the demo
exchange and use a read-only key when you only need market or account data.

## Placing an order

Build the order with a price in dollars strictly between zero and one. Use
a `Float64` for both price and count. The SDK accepts counts in hundredths
of a contract, so write one contract as `1.0`.

```julia
client = load_client();

order = submit(client, build(MyKalshiLimitOrderModel, (ticker = "KXBTCD-26DEC31-T100000",
    action = "buy", side = "yes", count = 1.0, price = 0.05)));

order.order_id
order.receipt
```

A V2 order write can return a compact receipt. The SDK preserves the ticker, normalized
side, subaccount and exchange index when known. `order.receipt` holds the
exchange record alone. To get a full order, call
`api(client, build(MyKalshiGetOrderEndpointModel, (order_id = order.order_id,)))`.
A read immediately after a write can still show the previous state or return 404.

## Batches and uncertain outcomes

Kalshi processes each order in a batch individually. With
`submit(client, orders; subaccount = 7)`, every entry uses subaccount 7.
An all-success response returns a vector of orders. If any entry fails,
catch [`BatchOrderError`](@ref) and inspect `outcomes` in input order. An
[`Order`](@ref) contains a successful receipt. An [`OrderFailure`](@ref)
contains the full error, an `outcome_unknown` flag and the client ID if supplied.
A successful order may already be resting or filled. Never repeat the whole
batch to recover one entry.

Give each new order a distinct `client_order_id`. A timeout, dropped response,
HTTP 408 or 5xx leaves the outcome unknown. Reconcile orders and fills on the
same market and subaccount, allowing time for delayed reads. Resubmit only
after establishing that the first attempt had no effect. Duplicate protection
ends when an order fills, expires or is canceled. See
[Kalshi's order error guide](https://docs.kalshi.com/getting_started/order_errors).

## Everything is quoted from the YES side

For a price `P` in dollars on the contract you name, the SDK sends the
following side and price on the YES book.

| what you mean | wire `side` | wire `price` |
| --- | --- | --- |
| buy YES at P | `bid` | P |
| sell YES at P | `ask` | P |
| buy NO at P | `ask` | 1 - P |
| sell NO at P | `bid` | 1 - P |

Buying NO at `0.58` and selling YES at `0.42` both produce an ask at `0.42`.
The returned order gives the exposure in `outcome_side` (NO) and the side of
the YES book in `book_side` (ask). Neither field identifies which action the
caller originally chose.

On a full read, `yes_price` and `no_price` sum to one dollar. The SDK reports
the price of the exposure in `price`, so both orders above have `price = 0.58`.
If the receipt has no price, the price fields stay `missing`.

## Market orders

The price of a market order is the worst price you will accept. With the
default `immediate_or_cancel`, the exchange can fill part of the order and
cancel the rest. Choose `fill_or_kill` if you require the entire quantity.

```@docs
MyKalshiLimitOrderModel
build(::Type{MyKalshiLimitOrderModel}, ::NamedTuple)
MyKalshiMarketOrderModel
build(::Type{MyKalshiMarketOrderModel}, ::NamedTuple)
Order
OrderFailure
BatchOrderError
KALSHI_TIME_IN_FORCE
KALSHI_SELF_TRADE_PREVENTION
submit
```

## Changing and cancelling

```@docs
amend
decrease
cancel
cancelall
```

**Routing.** Pass the returned order to reuse its market and account. If you
have only an order ID, supply `market_ticker` or a nonnegative `exchange_index`
to `decrease` and `cancel`. With an ID, also specify the subaccount if it
differs from the key's default. A 404 from the wrong shard can leave the
order open on its original shard.

**Amending.** Supply a price and a total count that includes contracts already
filled. For example, after two fills of one contract each, request five
contracts to leave three resting if there are no further fills. With an
`Order`, quote the price for its `outcome_side`. With an ID, provide `ticker`,
`action` and `side` and quote the price for the named side.

**Decreasing.** Use `reduce_by = 3.0` to take three contracts off the resting
quantity or `reduce_to = 3.0` to leave three resting. Choose one. A decrease
keeps the order's place in the queue.

## A full round trip

```julia
# Confirm the demo host before submitting the order.
client = load_client();
@assert client.base_url == KALSHI_DEMO_BASE_URL

# Choose a demo ticker and check the book before placing a limit order.
order = submit(client, build(MyKalshiLimitOrderModel, (ticker = ticker,
    action = "buy", side = "yes", count = 10.0, price = 0.05)));

# Check whether the order is resting. The read can lag the write.
resting = api(client, build(MyKalshiGetOrdersEndpointModel, (status = "resting",)));

# If all ten are still resting, take five off the book.
order = decrease(client, order; reduce_by = 5.0);

# Cancel the remaining contracts if the order is still open.
order = cancel(client, order);
```
