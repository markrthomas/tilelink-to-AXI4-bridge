import { defineRailway, github, project, service } from "railway/iac";

// Railway Infrastructure as Code for a DV repo: replaces railway.toml (Config as Code stops being read 2027-01-01).
// Apply from the repo root with the Railway CLI: `railway config plan`, review, then `railway config apply`.
// Names must match the project/services as Railway shows them: confirm with `railway config pull --json` before
// `railway config plan` (see dv-swarm-kit docs/railway-iac.md).  The swarm service is the one created 2026-12-21.

const REPO = "markrthomas/tilelink-to-axi4-bridge";
const GB = 1024 ** 3;

// Shared by every service: run-to-completion jobs on the prebuilt toolchain image (docker/Dockerfile.railway
// starts FROM CI's ghcr.io/.../dv-tools:tools-main), never restarted, 8 vCPU / 8 GB.
const batchDeploy = {
  restartPolicyType: "NEVER" as const,
  limitOverride: { containers: { cpu: 8, memoryBytes: 8 * GB } },
};

export default defineRailway(() => {
  // Batch: `make ci` + metrics, published to the metrics-data branch.  Auto-deploys on non-docs pushes to main.
  const batch = service("tilelink-to-axi4-bridge", {
    source: github(REPO, { branch: "main" }),
    build: {
      builder: "DOCKERFILE",
      dockerfilePath: "docker/Dockerfile.railway",
      watchPatterns: ["**", "!**/*.md", "!docs/**", "!doc/**", "!.github/**", "!LICENSE*"],
    },
    deploy: { ...batchDeploy, startCommand: "docker/entrypoint.sh ci" },
  });

  // Swarm B: one random-regression swarm session per deploy (Redeploy, or cron).  Variables set in Railway:
  // WITH_CLAUDE=1 (build arg: adds Claude Code + gh), CLAUDE_CODE_OAUTH_TOKEN, GITHUB_TOKEN (Contents + PRs write).
  // watchPatterns: only the task file, so ordinary pushes never start a swarm.
  const swarmB = service("tilelink-swarm-b", {
    source: github(REPO, { branch: "main" }),
    build: {
      builder: "DOCKERFILE",
      dockerfilePath: "docker/Dockerfile.railway",
      watchPatterns: ["docker/rr-swarm-task.md"],
    },
    deploy: { ...batchDeploy, startCommand: "docker/entrypoint.sh swarm --task docker/rr-swarm-task.md" },
  });

  return project("tilelink-to-axi4-bridge", {
    resources: [batch, swarmB],
    // Variables (tokens, WITH_CLAUDE) stay in Railway: IaC neither reads nor writes them.
    variables: { managed: false },
  });
});
