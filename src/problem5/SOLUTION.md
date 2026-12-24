# Problem 5: Fortify The Castle

## Summary

An exchange is robbed in three ways: someone signs a withdrawal they should not, someone makes the books say they own money they do not, or someone takes over the accounts of people who do. I went through the [Problem 1 design](../problem1/SOLUTION.md) looking for the cheapest route to each, and changed the design where a route was open.

- **Changed:** who may write to the log, who decides a withdrawal, how the origin is reached, how the core reaches the internet, and the single production account.
- **Added:** a custody account that decides and signs for itself, an admin plane, a log archive nobody in production can alter, and detection with the authority to halt withdrawals.
- **Accepted as it stood:** one region, public market data, and the Trading API as a trusted intermediary for orders.

No hop was added to the order path, so the Problem 1 latency budget stands. Withdrawals get slower on purpose.

## 1. Method and attackers

I worked from attacker goals, not from a checklist: for each asset, the cheapest path through the Problem 1 design, then the change that breaks it. Afterwards I walked each trust boundary with STRIDE to catch what that missed.

Assets, ranked by how irreversible a loss is:

1. Customer funds: the signing keys and the withdrawal path. An on-chain transfer cannot be recalled.
2. The ledger and the log that feeds it.
3. User accounts and API keys.
4. The people and pipelines that can change production.
5. Availability.

Attackers I assume: account-takeover crews, a capable group that targets exchanges through a phished engineer or a poisoned dependency, an insider or a stolen staff laptop, and extortion by DDoS.

## 2. Routes through the Problem 1 design

| # | Route | Why it worked in Problem 1 | Change |
|---|---|---|---|
| 1 | Forge a deposit, then withdraw it | One command log carries orders and funding, and any service that reaches MSK can append to it | C5 |
| 2 | Tell custody to pay out | The withdrawal workflow runs in the trading account and custody trusts its request | C3 |
| 3 | Use or steal the signing keys | Problem 1 drew custody as one box and said nothing about keys | C3 |
| 4 | Take over user accounts | Problem 1 did not require MFA, and nothing detects stuffed or stolen credentials | C4, C8 |
| 5 | Read API secrets from the database | HMAC secrets must be stored readable to verify signatures | C8 |
| 6 | Drain accounts by trading: with the Trading API compromised, sell a victim's assets to yourself at an absurd price | The engine accepts any order the API forwards | C13, partly accepted |
| 7 | Skip the edge | The load balancer is public, so WAF and CloudFront can be bypassed | C7 |
| 8 | Phish an engineer | One production account, no access model | C1, C2 |
| 9 | Poison a build or a dependency | Nothing restricts who deploys or what the core can call | C11, C12 |
| 10 | Erase the evidence, or ransom the data | Logs, backups and the log archive live where production roles can delete them | C9 |
| 11 | Knock it offline | Covered in Problem 1; rate rules added | C7 |

## 3. Updated architecture

```mermaid
flowchart TB
  U["Traders: web app, mobile, API bots"]
  STAFF["Staff"]:::added
  COG["Cognito, Plus tier<br/>MFA, compromised-credential checks"]:::changed

  subgraph EDGE["Edge"]
    CF["CloudFront + WAF<br/>managed rules, login protection, rate limits"]:::changed
    WEB["S3<br/>static web app"]
  end

  subgraph PROD["Production account: one VPC, three AZs, no internet route from the core"]
    ALB["Application Load Balancer<br/>accepts CloudFront only"]:::changed

    subgraph FG["ECS on Fargate"]
      API["Trading API<br/>step-up MFA, asymmetric API keys"]:::changed
      WS["WebSocket gateway"]
      MD["Market-data service"]
      PROJ["Projectors<br/>insert-only ledger role"]:::changed
    end

    subgraph CORE["ECS on dedicated EC2"]
      ME1["Matching engine, active<br/>price bands, hash-chained events"]:::changed
      ME2["Matching engine, standby"]
    end

    subgraph DATA["Managed data tier"]
      MSK["Amazon MSK<br/>IAM auth, one writer per topic"]:::changed
      VK["ElastiCache for Valkey"]
      AUR["Aurora PostgreSQL<br/>ledger"]
    end

    ASYNC["SQS, Lambda<br/>notifications, statements"]:::changed
    NET["Egress<br/>VPC endpoints for AWS APIs, DNS allowlist for the rest"]:::changed
  end

  subgraph CUSTODY["Custody account"]
    POLICY["Withdrawal policy service<br/>limits, cool-downs, velocity halt"]:::added
    SIGNER["Signer<br/>KMS keys, non-exportable"]:::added
    DEPOSITS["Deposit watcher<br/>only writer of funding commands"]:::added
  end

  subgraph SECURITY["Security and log-archive accounts"]
    ARCHIVE["CloudTrail, audit log, backups<br/>Object Lock, vault lock"]:::added
    DETECT["GuardDuty, Security Hub, Config<br/>reconciliation that halts withdrawals"]:::added
  end

  subgraph ADMIN["Admin plane"]
    SSO["IAM Identity Center<br/>hardware keys, no standing admin"]:::added
    TOOLS["Admin tools<br/>dual control"]:::added
  end

  subgraph LEGEND["Legend"]
    L1["Changed"]:::changed
    L2["Added"]:::added
    L3["As in Problem 1"]
  end

  CI["CI/CD account<br/>OIDC, signed images by digest"]:::added
  S3D["S3<br/>snapshots, log archive with Object Lock"]:::changed
  DR["DR region: pilot light"]
  CHAIN(("Blockchains"))

  U -. "sign-in" .-> COG
  U --> CF
  CF --> WEB
  CF --> ALB
  ALB --> API
  ALB --> WS
  API -- "order commands" --> MSK
  DEPOSITS -- "funding commands" --> MSK
  MSK --> ME1
  MSK -.-> ME2
  ME1 -- "events" --> MSK
  MSK --> API
  MSK --> PROJ
  MSK --> MD
  PROJ --> AUR
  PROJ --> VK
  PROJ --> ASYNC
  ASYNC -.-> NET
  MD --> VK
  VK --> WS
  API -- "withdrawal request" --> POLICY
  MSK -- "events, read-only" --> POLICY
  POLICY --> SIGNER
  SIGNER --> CHAIN
  CHAIN --> DEPOSITS
  STAFF --> SSO
  SSO --> TOOLS
  TOOLS -- "approvals" --> POLICY
  CI -. "deploys" .-> API
  CI -. "deploys" .-> ME1
  ME1 -.-> S3D
  MSK -.-> S3D
  MSK -. "audit copy" .-> ARCHIVE
  DETECT -. "halt" .-> POLICY
  AUR -.-> DR

  classDef changed fill:#FFE8B3,stroke:#B26A00,color:#3D2500
  classDef added fill:#C8F0D0,stroke:#1B7F3B,color:#0B2E13
```

Every account ships its logs to the log-archive account; those arrows are left out to keep the diagram readable.

## 4. The changes

Priority 0 blocks launch. Priority 1 follows in the first quarter.

| # | Change | Type | Protects against | Trade-off | Priority |
|---|---|---|---|---|---|
| C1 | Separate AWS accounts for production, custody, security and log archive, CI/CD and staging, under one organization with service control policies | Changed | One stolen role reaching everything | More accounts and cross-account plumbing to run | 0 |
| C2 | Staff sign in through IAM Identity Center with hardware keys. No IAM users, no standing admin, a sealed break-glass role. Admin tools sit behind their own entry and need two people for sensitive actions | Added | A phished engineer or a lone insider | Slower emergency access | 0 |
| C3 | Custody decides for itself. A policy service in the custody account checks every request against the engine's reservation event and the ledger, then asks the signer. Keys are KMS asymmetric keys that cannot be exported, and only the signer role may use them. The hot wallet holds a capped share of funds | Changed and added | A compromised trading account ordering payouts; key theft | Withdrawals take seconds longer; a second system to operate | 0 |
| C4 | Withdrawals require step-up MFA, a 24-hour wait for a new address, per-user and global limits, and an automatic halt when outflow is abnormal | Added | Account takeover turning into loss | Friction for honest users | 0 |
| C5 | MSK uses IAM authentication with one writer per topic. Funding commands move to their own topic that only the custody deposit watcher can write. Only the engine writes events | Changed | Forged deposits, forged events | Each service needs its own role and policy | 0 |
| C6 | Reconciliation halts instead of paging: ledger against engine, credits against on-chain deposits, and every KMS signature against an approved withdrawal | Changed | Any of routes 1 to 3 succeeding quietly | A false alarm stops withdrawals | 0 |
| C7 | The load balancer accepts traffic only from CloudFront. WAF gets managed rule sets, login protection and rate rules | Changed | Bypassing the edge; credential stuffing; floods | WAF cost per request | 0 |
| C8 | Cognito moves to the Plus tier for compromised-credential checks and adaptive sign-in. API keys become asymmetric by default, so only public keys are stored; they carry scopes and IP allowlists, and cannot withdraw | Changed | Account takeover; stolen API secrets | About US$300 a month more; a migration for API users | 0 for MFA, 1 for keys |
| C9 | Organization-wide CloudTrail and the audit log go to the log-archive account under Object Lock. Backups sit in a locked vault. The log archive in S3 gets Object Lock, and the engine chains each event batch to the previous one by hash | Added | Evidence erased, data ransomed, history rewritten | Storage cost; mistakes cannot be deleted either | 0 |
| C10 | GuardDuty, Security Hub and Config across the organization, plus alerts on what matters to an exchange: withdrawal anomalies, admin actions, unexpected engine leadership changes. Tested switches halt withdrawals, a market, or one account | Added | Slow detection | Alert load on a small team | 0 for the switches |
| C11 | The core has no route to the internet. AWS APIs are reached through VPC endpoints with policies; the few services that call out go through an egress tier with a DNS allowlist | Changed | An implant calling home or exporting data | Endpoint cost; friction for developers | 1 |
| C12 | Only the pipeline's role can deploy. Images are pulled by digest from our registry, signed, and verified before deploy (the provenance check from [Problem 4](../problem4/SOLUTION.md)). Engine and custody code needs two reviewers | Added | A poisoned build | Slower merges for critical code | 0 for pipeline-only, 1 for signing |
| C13 | The engine rejects orders priced far from the market and enforces per-account order limits | Added | Draining accounts through trades | Legitimate orders rejected in fast markets | 1 |
| C14 | Customer-managed KMS keys per data class, TLS on every connection, secrets in Secrets Manager with rotation, an insert-only database role for the ledger | Added | Data theft; a stolen database credential rewriting history | Key policies to maintain | 0 |

## 5. Priorities

**What I secure first, in order.** Each step is the ground the next one stands on.

1. Account boundaries and staff access (C1, C2). Every later control assumes them.
2. Custody and withdrawals (C3, C4). This is where a mistake cannot be undone.
3. Authority over the log, and reconciliation that halts (C5, C6).
4. The edge and user accounts (C7, C8).
5. Evidence and detection (C9, C10).

**What I would refuse to ship without.**

- Signing keys that cannot be exported, usable only through a policy check the trading account cannot bypass, with a capped hot wallet.
- Step-up MFA and a cool-down on withdrawals, and an automatic halt on abnormal outflow.
- One writer per log topic, so nobody but custody can credit an account.
- No staff access without SSO and a hardware key, and no single person able to approve a large withdrawal or change a limit.
- An audit trail that production cannot alter.
- Tested switches to halt withdrawals and trading.
- An external penetration test and a review of the custody design, with findings closed.

**What I defer, and until when.**

| Deferred | Until |
|---|---|
| Signing inside Nitro Enclaves, or a multi-party custodian | Before the hot-wallet cap is raised |
| Orders signed by the user and verified by the engine | After launch, with asymmetric keys in place (closes route 6) |
| Shield Advanced | The first serious attack, or when an hour of downtime costs more than its monthly fee |
| Inspecting all egress with a network firewall | When the egress tier grows beyond a handful of destinations |
| Mutual TLS between services | When services start calling each other directly |
| A bug bounty | After the penetration test findings are closed |

## 6. What I left out and the trade-offs I accepted

- **One region.** A region loss is an availability risk, priced in Problem 1.
- **Public market data stays unauthenticated and cached.** It is public by nature.
- **The Trading API remains a trusted intermediary for orders.** A compromised API tier can place orders until C13 and signed orders limit the damage. It cannot withdraw.
- **The engine sees every order in clear.** Insider front-running is handled by access control and audit, not by cryptography.
- **Cognito is a dependency for new sign-ins.** Existing sessions and API keys keep working if it is down.
- **Safety over availability for withdrawals.** A false alarm halts them. I accept that.
- **Left out:** KYC and personal-data handling, physical and cold-storage procedures, compliance mapping, and a staffed security operations function.

## 7. Facts I need

| Fact | How I would get it | Assumed meanwhile |
|---|---|---|
| Custody model: self-custody or a custodian, and the hot and cold split | Founders and compliance | Self-custody, a hot wallet capped at a small share of funds, cold storage offline with several key holders |
| Which chains launch first | Product | Bitcoin and Ethereum, whose key type KMS supports |
| Regulatory regime and data residency | Legal | Singapore, with no rule that forbids the design |
| Who approves withdrawals and who is on call | Operations | A small team, so automated halts carry the load |
| Staff identity provider and device management | IT | SSO exists and hardware keys can be mandated |
| What a loss would cost, and the insurance cover | Finance | Low appetite: the caps and halts are set tight |

## 8. Does Problem 1 still hold?

- **Latency:** nothing new sits on the order path. The signature check and WAF were already in the budget, MSK authentication happens when a connection opens, and price bands are a memory lookup.
- **Availability:** trading has no new dependency. Withdrawals can now stop automatically.
- **Cost:** Cognito Plus adds about US$300 a month at 30,000 users. I have not priced the endpoints, detection services and extra logging; I expect US$1,000 to 1,500 a month in total and would confirm it before committing.
