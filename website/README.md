# watershed website

Astro builds this site into `dist/`. Cloudflare Workers serves those static
assets; there is no server-rendered app or Cloudflare adapter.

## Build locally

Use Node 24, pnpm 11.13.1, and Gleam 1.18.1:

```sh
pnpm install --frozen-lockfile
pnpm build:cloudflare
pnpm preview:worker
```

Run these commands from `website/`. `build:cloudflare` installs Gleam if it
isn't on `PATH`, then runs `pnpm build`. The prebuild compiles the Gleam
runtime and samples, generates source snippets, and checks TypeScript. Builds
don't run tests; CI runs `pnpm test:unit` before the required browser integration gate.
The Gleam packages target JavaScript, so you don't need Erlang.
Set `GLEAM_VERSION` to override the compiler release used by the installer.

`preview:worker` serves the built site with Wrangler, including Workers'
redirect and HTML routing rules. Rebuild after changing source files.
`pnpm preview` still provides Astro's preview server.

## Cloudflare Workers Builds

Create a **Worker**, not a Pages project, and connect this Git repository.
Use these settings:

| Setting | Value |
| --- | --- |
| Worker name | `watershed-website` |
| Production branch | `main` |
| Root directory | `website` |
| Build command | `pnpm build:cloudflare` |
| Deploy command | `pnpm deploy` |
| Preview command | `pnpm deploy:preview` |
| Enable Preview Builds | Enabled |
| Build variable `PNPM_VERSION` | `11.13.1` |
| Build variable `GLEAM_VERSION` | `1.18.1` |

The checked-in `.node-version` selects Node 24. Leave automatic dependency
installation enabled; Cloudflare installs the website's dependencies before
running the build command. The website's `pnpm-workspace.yaml` permits the
native build steps for esbuild, sharp, and Wrangler's workerd runtime.

Keep the full repository checkout. The website imports Gleam code from the
root package, `watershed_lustre/`, `examples/`, and `tools/`. Leave build watch
paths unrestricted so changes outside `website/` also trigger a build.

Wrangler reads `wrangler.json` and uploads `dist/`. The empty `previews` block
enables Worker Previews; `pnpm deploy:preview` uploads the current branch's
assets without changing the production deployment. Cloudflare manages
deployment authentication for its Git-connected builds; don't add credentials
to the repository.

For a manual production deploy:

```sh
pnpm exec wrangler login
pnpm build:cloudflare
pnpm deploy
```

## Custom domain

Workers serves the live site at `watershed.tylerbutler.com`. The `routes`
entry in `wrangler.json` attaches this custom domain, so each deploy keeps it.
Cloudflare manages the DNS record and the certificate for the domain. Do not
add a DNS record for it yourself.

To move the domain to a different host, first remove the `routes` entry.
If you do not, the next Workers deploy attaches the domain again.

## Redirects and routing

`public/_redirects` provides permanent HTTP redirects for the four retired
guide URLs. Keep it aligned with Astro's `redirects`, which also preserves
those links during Astro preview. Workers serves directory index pages
without trailing slashes and returns 404 for missing paths, rather than
falling back to the home page.

See Cloudflare's [build settings], [build image], and [custom domains] docs.

[build settings]: https://developers.cloudflare.com/workers/ci-cd/builds/configuration/
[build image]: https://developers.cloudflare.com/workers/ci-cd/builds/build-image/
[custom domains]: https://developers.cloudflare.com/workers/configuration/routing/custom-domains/
