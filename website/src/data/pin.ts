import { execSync } from "node:child_process";

// The commit this site was built from: the pin shown in the install line.
// Workers Builds sets WORKERS_CI_COMMIT_SHA; local builds ask git.
function resolvePin(): string {
  const fromCi = process.env.WORKERS_CI_COMMIT_SHA?.trim();
  if (fromCi) return fromCi;
  try {
    return execSync("git rev-parse HEAD", { encoding: "utf8" }).trim();
  } catch {
    // ponytail: no git and no CI var (e.g. a tarball build) prints the
    // placeholder; set WORKERS_CI_COMMIT_SHA to pin such builds.
    return "<commit-sha>";
  }
}

export const pinnedSha = resolvePin();
