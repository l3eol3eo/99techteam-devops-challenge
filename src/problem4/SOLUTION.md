# Problem 4: Ship It Twice

## Summary

Two pipelines, one per application, with the same shape: verify every pull request; on `main`, build once, deploy that build to staging, wait for a person, then deploy the same build to production. A rollback is a deploy of an earlier build. Nothing in GitHub holds an AWS key.

Nothing here has run on GitHub or against AWS. What could run locally did: the apps' tests, three linters, and the deploy scripts against an AWS API emulator.

## 1. Assumptions

| Assumption | Why |
|---|---|
| This folder is the root of the product repository | GitHub only runs workflows from `.github/workflows` at a repository root, so inside this submission they are files, not running pipelines |
| The two applications are mine | The task supplies none, and lint, test and build steps need something real. Both are tiny and have no dependencies. Everything stack-specific sits behind `npm run lint`, `npm test` and one package script |
| The backend is a systemd service on at least two EC2 instances behind a load balancer, with Node and the CodeDeploy agent in the machine image | A rolling deploy needs a second instance to stay up. With one, each deploy is a short outage |
| The frontend is a private S3 bucket behind CloudFront, with the API on the same domain under `/api` | A same-origin API means one build serves every environment |
| Staging and production are separate AWS accounts, each a GitHub Environment with its own role and variables | A mistake or a leaked permission stays inside one account |
| Trunk-based flow on github.com with hosted runners, on a plan that includes artifact attestations and dependency review | Every merge to `main` must be releasable |
| No database migrations | They need their own step, which I left out |

## 2. What "production ready" means here

| Property | How the pipelines meet it |
|---|---|
| Nothing reaches `main` unverified | Lint, tests, `npm audit` and dependency review on every pull request |
| Every environment runs the same bytes | One build per commit, stored write-once in S3 under the commit SHA |
| Only this repository's pipeline can produce a deployable build | Provenance is attested at build and verified before every deploy, pinned to the building workflow |
| No stored cloud credentials | GitHub OIDC, with one IAM role for publishing and one per environment for deploying |
| A person approves production | The `production` environment requires reviewers and accepts only `main` |
| A deploy does not cause downtime | Backend: one instance at a time, each must report the new version before the next. Frontend: fingerprinted assets first, `index.html` last |
| A bad release is undone in minutes | A failed rollout rolls back by itself; the rollback workflow redeploys any earlier build without rebuilding |
| Deploys are serialized, bounded and traceable | One deploy per environment at a time, timeouts everywhere, and each app serves its commit SHA, which the smoke test checks |
| The pipeline itself is hardened | No default permissions, actions pinned to commits, no untrusted input in shell lines, workflows linted in CI, Dependabot, code owners on pipeline files |

## 3. How the pipelines work

```mermaid
flowchart LR
  PR["Pull request"] --> V["verify<br/>lint, test, audit,<br/>dependency review"]
  M["Merge to main"] --> V2["verify"] --> B["build once<br/>package, attest,<br/>store by commit SHA"]
  B --> S["deploy to staging<br/>fetch, verify, roll out,<br/>smoke test"]
  S --> G{"approval"}
  G --> P["deploy to production<br/>the same artifact"]
  R["rollback<br/>manual, any earlier commit"] -.-> S
  R -.-> P
```

| Workflow | Role |
|---|---|
| [`backend.yml`](.github/workflows/backend.yml), [`frontend.yml`](.github/workflows/frontend.yml) | Verify runs on every pull request, so it can be a required check. On `main`, a change under the app's paths runs verify, build, staging, production |
| [`deploy-backend.yml`](.github/workflows/deploy-backend.yml), [`deploy-frontend.yml`](.github/workflows/deploy-frontend.yml) | Reusable. Called by the pipelines and by rollback, so a rollback takes the same path as a release |
| [`rollback.yml`](.github/workflows/rollback.yml) | Manual: application, environment, commit SHA |
| [`lint.yml`](.github/workflows/lint.yml) | shellcheck, actionlint and zizmor on every pull request |

**Backend deploy.** The job assumes the environment's role, fetches the artifact and verifies its provenance. [`scripts/deploy-backend.sh`](scripts/deploy-backend.sh) then asks CodeDeploy for a one-at-a-time rollout with automatic rollback, and polls until success, failure or a 30-minute limit, at which point it stops the deployment. On each instance the bundle's hooks stop the service, point a `current` symlink at the new release, start it, and wait until `/version` reports the new commit. Last, [`scripts/smoke.sh`](scripts/smoke.sh) checks the public URL.

**Frontend deploy.** After the same fetch and verify, [`scripts/deploy-frontend.sh`](scripts/deploy-frontend.sh) uploads the fingerprinted assets with a one-year immutable cache and deletes nothing. It then replaces `index.html` and `version.json` with `no-cache` and invalidates those two paths. Pages already open keep working, because their assets are still there.

**Configuration.** Repository variables: `AWS_REGION`, `ARTIFACT_BUCKET`, `ARTIFACT_ROLE_ARN`. Per environment: `DEPLOY_ROLE_ARN`, `CODEDEPLOY_APPLICATION`, `CODEDEPLOY_GROUP`, `API_URL`, `SITE_BUCKET`, `DISTRIBUTION_ID`, `SITE_URL`.

## 4. Security model

Each role trusts GitHub's OIDC provider for one purpose only. The production deploy role, for example:

```json
{
  "Effect": "Allow",
  "Principal": { "Federated": "arn:aws:iam::<account>:oidc-provider/token.actions.githubusercontent.com" },
  "Action": "sts:AssumeRoleWithWebIdentity",
  "Condition": {
    "StringEquals": {
      "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
      "token.actions.githubusercontent.com:sub": "repo:<org>/<repo>:environment:production"
    }
  }
}
```

- **Publishing role:** may only put objects under the artifact bucket, and only from `main`.
- **Backend deploy role:** may create, read and stop deployments for one CodeDeploy group, and read artifacts.
- **Frontend deploy role:** may write to one site bucket, invalidate one distribution, and read artifacts.

Some protection lives in repository settings, not files: required checks and review on `main`, reviewers on `production`, an Actions policy that allows only pinned actions, and secret scanning with push protection.

## 5. Verification

| What | Result | Evidence |
|---|---|---|
| Both apps: install, lint, tests, audit | Pass | [`evidence/01-app-tests.txt`](evidence/01-app-tests.txt) |
| Scripts and hooks: shellcheck | No findings | [`evidence/02-linters.txt`](evidence/02-linters.txt) |
| Workflows: actionlint and zizmor | No findings | [`evidence/02-linters.txt`](evidence/02-linters.txt) |
| Deploy scripts against an AWS API emulator | 17 of 17 checks | [`evidence/03-deploy-scripts.txt`](evidence/03-deploy-scripts.txt) |

The emulator run shows that old assets survive both a new release and a rollback, that cache headers are set, that an artifact cannot be overwritten, that CodeDeploy receives the intended request, and that a rollout which never finishes fails the job. To repeat it:

```bash
./scripts/test-deploys.sh
```

One note on syntax: the workflows call each other with `$/`, which GitHub has recommended since July 2026. The current actionlint release predates it, so the lint workflow ignores that one message. I also ran actionlint with `$/` rewritten to `./`, which validates the inputs of every call.

Not run: any workflow on GitHub, OIDC, attestations, the CodeDeploy rollout and the instance hooks, real S3 and CloudFront, and the approval gate. The emulator records a CodeDeploy deployment but never executes it.

## 6. Deliberately left out

- Infrastructure as code for the AWS side: buckets, CloudFront, the instance group, CodeDeploy and the IAM roles.
- Database migrations.
- Canary or blue/green traffic shifting. One at a time is the simplest safe default.
- Preview environments, browser tests, load tests and dynamic security testing.
- Pruning old frontend assets, which needs a rule that never deletes what a live `index.html` references.
- SBOMs and image scanning, since no container is built.
- Notifications, and a compatibility gate between frontend and backend versions.
