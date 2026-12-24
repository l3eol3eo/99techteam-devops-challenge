# Problem 1: Building Castle In The Cloud

## Summary

A spot exchange on AWS, in one region across three Availability Zones (AZs). Every order is appended to a replicated log (Amazon MSK) and consumed by a single-threaded, in-memory matching engine that runs as an active/standby pair on dedicated EC2 nodes. Stateless services run on ECS Fargate. Aurora PostgreSQL is the accounting system of record and is deliberately not on the order path.

500 requests per second is a small workload. The design therefore spends its effort on ordering, durability and failure isolation instead of raw throughput. It keeps 38 ms of the 100 ms p99 budget in reserve and costs about US$5,200 a month at list price.

## 1. Scope and assumptions

I picked the spot-trading core because it contains the hard infrastructure problems: strict ordering, durable acknowledgement, low-latency reads and wide fan-out.

- **In scope:** sign-in and API keys; placing and cancelling orders; matching and balances; market data and private order updates over WebSocket; ledger and trade history; deposits and withdrawals as an asynchronous workflow up to the custody boundary.
- **Out of scope:** margin, futures, earn, P2P, fiat ramps, KYC vendor integration, and custody internals. Security is treated in Problem 5; this document keeps only the baseline that shapes the topology.

The brief leaves the following open. Each one changes the sizing, so I state what I assumed.

| Topic | Assumption |
|---|---|
| 500 requests/s | Peak rate of REST calls at the load balancer; the average is 30% of peak. 20% are order writes (100 orders/s at peak), 80% are reads. |
| WebSocket | 10,000 concurrent connections at peak, 4,000 on average, about 1 KB/s each. Not counted in the 500 requests/s. |
| p99 < 100 ms | Measured by a load generator in the same region calling the public endpoint, so CloudFront, WAF and the load balancer are inside the number and the user's last mile is not. Counted per request class over a calendar month. |
| Availability | 99.95% a month for order entry, about 22 minutes of downtime. This is my objective, not an AWS guarantee (section 4). |
| Durability | No loss of acknowledged orders or ledger entries inside the region. Region loss: trades and balances up to 1 minute old may be lost, every open order is cancelled, and trading is back within 4 hours. |
| Region | Singapore (ap-southeast-1), with disaster recovery in Tokyo (ap-northeast-1). Nothing depends on this choice. |
| Users | 30,000 monthly active users. |
| Team | A platform team of 3 to 5 engineers, so managed services win unless they cost latency or correctness. |

## 2. Architecture overview

```mermaid
flowchart TB
  U["Traders: web app, mobile, API bots"]
  COG["Cognito<br/>sign-in, MFA"]

  subgraph EDGE["Edge"]
    CF["CloudFront + WAF<br/>TLS, flood absorption, caching"]
    WEB["S3<br/>static web app"]
  end

  subgraph VPC["Region: one VPC across three Availability Zones"]
    ALB["Application Load Balancer"]

    subgraph FG["ECS on Fargate: stateless, spread over three AZs"]
      API["Trading API<br/>auth, rate limits, validation"]
      WS["WebSocket gateway<br/>market and private streams"]
      MD["Market-data service<br/>depth, trades, candles"]
      PROJ["Projectors<br/>ledger and read models"]
    end

    subgraph CORE["ECS on dedicated EC2"]
      ME1["Matching engine<br/>active, AZ a"]
      ME2["Matching engine<br/>hot standby, AZ b"]
    end

    subgraph DATA["Managed data tier: Multi-AZ"]
      MSK["Amazon MSK<br/>command log and event log"]
      VK["ElastiCache for Valkey<br/>read models, pub/sub, rate limits"]
      AUR["Aurora PostgreSQL<br/>ledger, orders, trades"]
    end
  end

  ASYNC["SQS, Lambda, Step Functions<br/>withdrawals, notifications, statements"]
  CUST["Custody service<br/>separate AWS account"]
  S3D["S3<br/>engine snapshots, log archive"]
  DR["DR region: pilot light<br/>Aurora Global Database, S3 replication"]

  U -. "sign-in" .-> COG
  U --> CF
  CF --> WEB
  CF --> ALB
  ALB --> API
  ALB --> WS
  API -- "1 command" --> MSK
  MSK -- "2 ordered commands" --> ME1
  MSK -.-> ME2
  ME1 -- "3 events" --> MSK
  MSK -- "4 result" --> API
  MSK --> PROJ
  MSK --> MD
  PROJ --> AUR
  PROJ --> VK
  MD --> VK
  VK -- "pub/sub" --> WS
  API -- "reads" --> VK
  API -- "history" --> AUR
  ME1 -. "snapshots" .-> S3D
  MSK -. "archive" .-> S3D
  PROJ --> ASYNC
  ASYNC --> CUST
  AUR -. "replication" .-> DR
  S3D -. "replication" .-> DR
```

All compute and data sit in private subnets. Only CloudFront and the load balancer face the internet. Route 53, the DynamoDB lease table and CloudWatch are left off the diagram to keep it readable; they are in the table in section 3.

**How an order flows** (the numbers match the diagram):

1. The Trading API verifies the request signature against a cached API key, applies rate limits, validates the order and appends a command to the command log in MSK. The append is acknowledged only once it is replicated across AZs.
2. The active matching engine reads commands in log order. It holds the order books and the available balances in memory, so the funds check and the match are one single-threaded step with no locks.
3. The engine writes the resulting events (accepted, trade, cancelled, rejected, balance change) to the event log, in the same Kafka transaction that records how far it has read.
4. The API task holding the HTTP request tails the event log and returns the result. If nothing has arrived 70 ms after the request reached the API, it answers "accepted, pending" and the client gets the outcome on its private stream. That caps an order at 87 ms even when the engine is slow.

Everything else consumes the event log asynchronously:

- **Projectors** write the double-entry ledger and the order and trade history to Aurora, and keep read models (open orders, balances, order-book snapshots, tickers) in Valkey. Each projector stores its log position in the same database transaction as the rows it writes, so a replay cannot post twice.
- **The market-data service** builds depth updates, trades and candles and publishes them through Valkey pub/sub to the WebSocket gateways.
- **Withdrawals, notifications and statements** run as serverless workflows. A withdrawal first reserves funds through the engine, so trading and withdrawals cannot spend the same balance.

**Why the log sits in the middle.** One ordered, replicated log provides a deterministic sequence for matching, durability across AZs before anything is acknowledged, and replay. Engine state is a function of the log: a standby, a new read model or an audit is rebuilt from a snapshot in S3 plus the log that follows it. Because the database is off the order path, an Aurora failover delays history and accounting but does not stop trading. A reconciliation job continuously compares engine balances with ledger balances, and any difference pages someone.

**Latency budget for placing an order.** These are design targets, to be proven by a load test before launch.

| Hop | p99 budget |
|---|---|
| CloudFront and WAF | 10 ms |
| Load balancer | 2 ms |
| Trading API: signature check, rate limit, validation | 5 ms |
| Append the command to MSK across three AZs | 15 ms |
| Engine: fetch, funds check, match | 5 ms |
| Commit the events (Kafka transaction) | 20 ms |
| API reads the event and responds | 5 ms |
| **Total** | **62 ms** |

The total adds up worst cases, so the real p99 will be lower. The remaining 38 ms absorbs garbage-collection pauses, cross-AZ jitter and broker leader elections. Reads, which are 80% of the traffic, come from Valkey and are budgeted at 25 ms through the same edge.

**How the target is proven.** A load test must pass before launch and after any change to the order path:

- **Steady state:** 500 requests/s in the assumed mix for 30 minutes, p99 under 100 ms for each request class, fewer than 0.1% errors.
- **Burst:** a step to 1,500 requests/s for 10 minutes, same latency limit, with at most 1% of requests refused while auto scaling adds tasks.
- **Failover under load:** kill the active engine at 500 requests/s. Order entry resumes within 10 s, no acknowledged order is lost and no fill is duplicated.
- **AZ loss under load:** the same check with a Fault Injection Service experiment.

## 3. Why each service, and what I considered instead

| Role | Choice | Why | Considered instead |
|---|---|---|---|
| DNS | Route 53 | Health-checked records, and the switch to the DR region | An external DNS provider: no gain here, one more vendor |
| Edge | CloudFront with AWS WAF | Terminates TLS near users, absorbs floods before they reach the VPC, caches public market-data snapshots for 1 s, serves the web app from S3 | Global Accelerator: static IPs and fast failover, but no caching or WAF; worth adding for API traders later. Exposing the load balancer directly: cheaper, but the origin takes every flood |
| Sign-in | Cognito (Essentials tier) | Sign-up, sign-in, MFA and passkeys without building an identity service. API bots do not use it; they sign requests with API keys | Self-built auth: full control, but security-critical code I would not want to own on day one. Auth0 or Okta: capable, pricier, an external dependency in the login path |
| Entry point | Application Load Balancer | One entry for REST and WebSocket, health checks, cross-zone balancing | API Gateway: about US$480 (HTTP API) to US$1,600 (REST API) a month for requests alone at this volume, against about US$110 for the load balancer, plus added latency. Network Load Balancer: better for very large socket counts, a later step |
| Stateless compute | ECS on Fargate, Graviton | Runs the Trading API, WebSocket gateway, market data and projectors. No nodes to patch, one IAM role and security group per service, scales out in about a minute | EKS: what AWS's reference design uses, and the better fit once many teams ship many services; at this size its control plane, add-ons and upgrades are overhead. Lambda: cold starts and no long-lived sockets |
| Matching engine | ECS on dedicated EC2, 2 x c7g.large in two AZs | Single-threaded and stateful. It needs a whole core, no noisy neighbors, and replacement only when I decide | Fargate: little control over CPU placement, and AWS can retire tasks for maintenance. Cluster placement group: lowest latency, but one AZ only (section 4) |
| Command and event log | Amazon MSK, 3 x kafka.m7g.large, replication factor 3, minimum 2 in-sync replicas | Total order per partition, no data loss inside the region, replay, and transactions for exactly-once event publication | Kinesis Data Streams: its consumer propagation delay of 70 to 200 ms breaks the budget alone. SQS FIFO: no replay and not a shared log. A table in Aurora: puts the database on the order path. A self-run Raft or Aeron cluster: fastest, and the destination if the target tightens, but a consensus system to operate |
| Read models, fan-out, rate limits | ElastiCache for Valkey, primary and replica in two AZs | Sub-millisecond reads keep 80% of the traffic far inside the budget, pub/sub feeds the WebSocket gateways, and everything in it can be rebuilt from the log | MemoryDB: durable, which derived data does not need. DynamoDB with DAX: more moving parts. The Redis OSS engine: the same thing, 25% more expensive on ElastiCache |
| System of record | Aurora PostgreSQL, writer and reader in different AZs | Double-entry ledger, order and trade history, users, API keys, configuration. Constraints and SQL suit accounting and reconciliation, storage spans three AZs, failover is automatic | RDS PostgreSQL Multi-AZ: cheaper, slower failover. DynamoDB: the right home for history at ten times the scale, awkward for ledger invariants. Aurora DSQL: active-active across regions, but young, and its optimistic concurrency turns hot ledger rows into retries |
| Engine leader lease | DynamoDB, one small table | Conditional writes give the engine pair a lease with a fencing token, and there is nothing to run | ZooKeeper or etcd: another cluster. A lock in Aurora: ties engine failover to database failover |
| Durable objects | S3 | Engine snapshots, long-term log archive, static web app, exports. Replicates to the DR region | EBS: tied to one AZ. EFS: far more expensive per GB |
| Asynchronous work | SQS, EventBridge, Lambda, Step Functions | The withdrawal workflow with its approval steps, notifications and statements. No latency requirement and bursty load, so pay per use with built-in retries | More ECS services: always-on cost for occasional work |
| Observability | CloudWatch metrics, logs and alarms, OpenTelemetry traces | Enough for one team. Dashboards and alarms on order latency, engine lag, in-sync replicas and replica lag | Managed Prometheus and Grafana: better at high cardinality, a later step. Datadog: the best experience, at significant cost |

## 4. High availability

Three rules shape the design:

1. **Any two AZs carry the peak.** Six API tasks run across three AZs and each must sustain 250 requests/s under load test. Six tasks therefore carry a threefold burst without waiting for scaling, and the four left after an AZ loss still carry twice the peak.
2. **Nothing on the order path waits for a database.**
3. **Every stateful component is either managed Multi-AZ** (MSK, Aurora, Valkey) **or rebuildable from the log** (engine, read models).

| Failure | What happens | Effect on trading |
|---|---|---|
| An API or gateway task dies | The load balancer stops routing to it within about 10 s and ECS starts a replacement | None. WebSocket clients reconnect |
| The engine process or its node dies | The standby takes the lease (target: under 10 s) and resumes at the last committed command. Kafka fences the old engine's producer, so a stale engine cannot publish. Orders queued during the gap are expired instead of being executed late | Matching pauses for up to 10 s and the affected orders must be resent |
| A Kafka broker is lost | Leadership moves to an in-sync replica and producers retry | A few seconds of higher latency |
| The Aurora writer is lost | The reader is promoted, typically in under a minute | None. History and ledger writes catch up from the log |
| The Valkey primary is lost | The replica is promoted. Rate limiting falls back to per-task limits, and read models can be rebuilt from the log | Reads and streams degrade for seconds |
| A whole AZ is lost | All of the above at once. The load balancer and ECS shift load to the two remaining AZs | A pause of up to 10 s if the active engine was there |
| A bad release | ECS rolling deployment with circuit breaker and alarm-based rollback. The engine is upgraded standby first, followed by a planned failover, which also rehearses failover on every release | Limited to the first tasks replaced |
| The whole region is lost | Manual failover to Tokyo, described below | Trading halts, target under 4 hours. Open orders are cancelled |

I would prove this table with AWS Fault Injection Service experiments (AZ power interruption, broker kill, database failover) before launch and every quarter after.

**Overload.** Each request class has its own rate limit and worker pool, so a flood of reads cannot starve orders. When saturated, the platform refuses work in a fixed order: new WebSocket connections, then public market-data calls, then private reads, then new orders. Cancels are never refused, because a trader must always be able to reduce risk. If the engine falls more than 50 ms behind the command log, new orders are refused until it catches up.

**The 99.95% objective is mine, not AWS's.** CloudFront and Amazon MSK are each backed by a 99.9% uptime commitment; Aurora and ElastiCache Multi-AZ by 99.99%. A month in which CloudFront or MSK ran at its floor would miss 99.95%. I accept that risk instead of paying for a second CDN or a second log, because those figures are the point at which AWS pays credits, not what the services normally deliver.

**Disaster recovery.** A pilot light runs in Tokyo: an Aurora Global Database secondary, which normally lags by under a second and is alarmed at 30 s, plus replicated images and the stack defined as code. Engine snapshots and the log archive are copied by S3 for audit only. S3's replication commitment is 15 minutes even with Replication Time Control, so recovery does not depend on them. Recovery rebuilds from the ledger, not from the log:

1. A person declares the region lost. Promotion is never automatic, because promoting during a partial outage could create two ledgers.
2. The Aurora secondary is promoted, and Terraform creates the Kafka cluster, the cache and the compute.
3. The engine starts with balances loaded from the ledger and empty order books. Every open order is cancelled and clients resubmit.
4. Trading resumes after ledger totals reconcile. Withdrawals resume last.

Trades from the final seconds that never reached Tokyo are identified from the primary's log when the region returns, then settled or reversed under a written procedure. Both targets are assumptions until a DR exercise measures them.

Buying the time down has a price. Keeping a Kafka cluster and a cache running in Tokyo costs roughly US$800 a month more at Singapore prices and should bring the return to about 1 hour. A full warm standby costs several thousand dollars a month. At this size I would start with the pilot light and let the business choose.

I do not run active-active across regions. A market has one order book, so one engine has to be authoritative, and synchronous replication between regions would consume most of the latency budget.

**Where this deviates from AWS's reference architecture.** AWS's exchange reference design (October 2026) keeps the gateway, sequencer and matching engine in a single AZ inside a cluster placement group, with brokerless messaging and a Raft cluster, and treats a second AZ as a warm-standby recovery layer. That is the right answer for sub-millisecond matching. My target is 100 ms, so I made the opposite trade: I spend about 35 ms of the budget on a replicated broker in the order path. In return, an AZ failure is handled automatically, loses no acknowledged order, and leaves no consensus cluster for a small team to operate. If market makers later demand single-digit milliseconds, the order path moves to that single-AZ design and MSK stays as the backbone behind it.

## 5. Scaling plan

The design carries roughly three times the stated peak without any change: API tasks scale on requests per task, WebSocket gateways on connection count, and at 100 orders/s the engine uses a small fraction of one core. Beyond that, each step has a trigger that is measured, not guessed.

| Trigger | Change |
|---|---|
| Requests per API task above target | ECS auto scaling adds tasks. No design change up to several thousand requests/s |
| More than about 50,000 sockets, or stream traffic dominating the bill | A dedicated WebSocket fleet behind a Network Load Balancer, harder conflation and compression, binary encoding for heavy consumers |
| Engine thread above 50% of a core, or command lag above 10 ms | Split the core into two stages: a risk stage sharded by account that reserves funds, and matching shards by symbol group, each an active/standby pair on its own partition |
| Aurora writer above 60% CPU, or history tables dominating storage | Move order and trade history to DynamoDB or time-partitioned tables with cold partitions in S3. The ledger stays relational |
| Read models outgrow one node | Valkey cluster mode with shards |
| The latency target tightens below about 20 ms | The single-AZ order path from the AWS reference design: cluster placement group, Raft or Aeron |
| Users concentrate on other continents | Regional edge stacks (API, streams, market-data replicas) that route orders to the market's home region, and Global Accelerator for API traders |
| Many teams and services | Revisit EKS, and split the platform into cells so one failure affects a fraction of users |

Capacity commitments (Savings Plans, reserved nodes) come after two months of real usage, not before.

## 6. Cost

On-demand list prices for Singapore, read from AWS's public price files in December 2026, at 730 hours a month. Traffic-driven lines use the averages from section 1.

| Item | Sizing | US$ per month |
|---|---|---|
| ECS Fargate (Graviton) | 15 tasks of 1 vCPU and 2 GB | 540 |
| Matching engine | 2 x c7g.large plus disks | 130 |
| Amazon MSK | 3 x kafka.m7g.large, 300 GB | 595 |
| Aurora PostgreSQL | 2 x db.r7g.large, 200 GB, I/O | 540 |
| ElastiCache for Valkey | 2 x cache.m7g.large | 230 |
| Load balancer | 1 ALB, about 15 capacity units | 110 |
| NAT gateways | 3, light traffic | 140 |
| CloudFront and WAF | 390 million requests, 11 TB out | 2,050 |
| Cognito | 30,000 monthly active users | 300 |
| Observability | 150 GB of logs, metrics, traces | 200 |
| DR pilot light | Aurora secondary, replication | 290 |
| Everything else | S3, KMS, Route 53, DynamoDB, SQS, Lambda | 100 |
| **Total** | | **about 5,200** |

Three observations:

- **Edge delivery is about 40% of the bill** and grows with market-data bytes, not with orders. That is where cost work pays off: conflation, compression, and CloudFront's flat-rate Premium plan (US$1,000 a month for 500 million requests and 50 TB, WAF included), which would roughly halve this line. I have not confirmed that WebSocket traffic qualifies for that plan.
- **MSK, Aurora and Valkey are a fixed floor of about US$1,365** at their smallest production-grade Multi-AZ sizes. MSK is the most over-provisioned piece at 100 orders/s; that is the price of keeping the database off the order path.
- **What I would not cut:** a NAT gateway per AZ, the second engine node, or the standby replicas. Savings come from Graviton (already used everywhere) and from commitments once usage is known.

## 7. Deliberately left out

- Multi-region active-active, Kubernetes, and a custom consensus layer. Each has a trigger in section 5.
- A warm standby region. The pilot light and its 4-hour return are a cost decision, priced in section 4.
- A FIX gateway and colocation for market makers.
- An analytics warehouse. The log archive in S3 is the starting point.
- Interface VPC endpoints for every AWS API. Only the free S3 and DynamoDB gateway endpoints are in; the rest is a security decision and belongs to Problem 5.
- Custody design and the security architecture as a whole (Problem 5), and delivery pipelines (Problem 4). Infrastructure is defined in Terraform.

## 8. Questions I would ask before building

1. Is 500 requests/s a peak or an average, and what is the real split between orders and reads?
2. Who are the latency-sensitive clients? If they are market makers, 100 ms is too loose for them and the order path changes (section 4).
3. Which jurisdictions and data-residency rules apply? That decides the region pair.
4. Is the matching engine built or bought? The design assumes a deterministic engine that can replay a log.
5. How many markets are planned for the first year? That decides when sharding starts.
6. Is a 4-hour return after a region loss acceptable to the business and the regulator?

## References

- AWS Web3 Blog, "Build a digital assets exchange on AWS: A reference architecture", 26 October 2026: https://aws.amazon.com/blogs/web3/build-a-digital-assets-exchange-on-aws-a-reference-architecture/
- AWS Price List bulk files for ap-southeast-1, published December 2026: https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/index.json
