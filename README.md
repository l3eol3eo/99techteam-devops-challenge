# DevOps Challenge

My answers to the five problems of the DevOps Challenge. Each answer is one `SOLUTION.md`. The hands-on problems also carry the code, the scripts that test it, and the output of my own runs.

| # | Problem | Answer | Also in the folder |
|---|---|---|---|
| 1 | Building Castle In The Cloud | [src/problem1/SOLUTION.md](src/problem1/SOLUTION.md) | |
| 2 | Diagnose Me Doctor | [src/problem2/SOLUTION.md](src/problem2/SOLUTION.md) | A lab that fills a disk under NGINX, and its transcript |
| 3 | Debugging issues within system | [src/problem3/SOLUTION.md](src/problem3/SOLUTION.md) | The fixed stack, ten failure scenarios, before and after runs |
| 4 | Ship It Twice | [src/problem4/SOLUTION.md](src/problem4/SOLUTION.md) | The workflows, two small apps, deploy scripts and their tests |
| 5 | Fortify The Castle | [src/problem5/SOLUTION.md](src/problem5/SOLUTION.md) | |

Problem 5 builds on Problem 1, so read those two in order. The other three stand alone.

## Running the hands-on parts

You need Docker with Compose, bash, and Node.js 22 or later for Problem 4. First runs take longer, because images are built and pulled.

```bash
# Problem 2: fill a stand-in disk three ways
./src/problem2/lab/run.sh

# Problem 3: ten failure scenarios against the fixed stack (about four minutes)
(cd src/problem3 && ./scripts/verify.sh)

# Problem 4: app tests, then the deploy scripts against an AWS API emulator
(cd src/problem4/backend && npm ci && npm test)
(cd src/problem4/frontend && npm ci && npm test)
(cd src/problem4 && ./scripts/test-deploys.sh)
```

## What was verified and what was not

- **Run on one machine** (an arm64 laptop with Docker in a 4-CPU VM): the Problem 2 lab, the Problem 3 scenarios, and the Problem 4 tests, linters and emulator checks. The outputs are in each problem's `evidence/` folder.
- **Not run:** anything on AWS, and the Problem 4 workflows on GitHub.
- **Designs, not measurements:** Problems 1 and 5. Their latency figures are budgets and their costs are list prices.

## Notes on the challenge text

- The README inside `src/problem3` is headed "Problem 4", and the challenge page's Problem 3 points to it. I treat the folder name as the identifier.
- Problem 2 mentions two production issues but describes one. I answer the one described.
- This repository was cloned from the template at commit `d514e60` and is not a fork.
