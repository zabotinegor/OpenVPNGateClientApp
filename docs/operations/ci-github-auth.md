# CI GitHub authentication

| Need | Credential | Scope |
|---|---|---|
| Check out the private `media` submodule (release builds only) | Installation token of the `ovg-media-read-zabotinegor` GitHub App, minted per job | Contents: read on `OpenVPNGateClientMedia` only, expires within an hour, revoked at job end |
| `src/external/OpenVPNEngine` and its submodules | None (public repositories) | - |
| Release tags and GitHub releases | The job's built-in `GITHUB_TOKEN` | `contents: write` on this repository, release jobs only |

No personal access token is used. `GH_PAT` is obsolete and can be deleted once a release has succeeded.

Configuration: repository variable `MEDIA_APP_CLIENT_ID`, and the secret `MEDIA_APP_PRIVATE_KEY` in two environments
(never a repository secret):

| Environment | Admits | Holds | Used by |
|---|---|---|---|
| `release-signing` | `main` only | `MEDIA_APP_PRIVATE_KEY`, secret `APP_SIGNING_KEY`, variable `APP_SIGNING_KEY_ID` | `release-by-main` |
| `media-read` | `main`, `dev`, release tags | `MEDIA_APP_PRIVATE_KEY` | `release-by-dev`, `release-by-tag`, `media-validate` |

A job can use only one environment, hence the second copy of the media key. The request signing key never goes into
`media-read`. The App has no webhook and is installed on the media repository only. Rotate by generating a new private
key in the App settings, replacing the secret **in both environments**, then deleting the old key.

Tags created with `GITHUB_TOKEN` do not start other workflows. This changes nothing today: automated tags contain
`-auto`, which `release-by-tag.yml` ignores. Manually pushed `v*` tags still start it.

## Why pull request builds never get the key

A same-repository pull request runs its own workflow files, so any secret it can reference can be copied by its author,
and a copied App private key keeps working until rotated. Therefore:

- pull request and integration builds use `scripts/ci/placeholder_media.py` instead of the `media` submodule, so their
  APKs carry placeholder icon, banner and splash images;
- only the `release-by-*` jobs and `media-validate.yml` can read the media key. All but `release-by-main` use the
  `media-read` environment, whose deployment policy admits `main`, `dev` and
  exact `vX.Y.Z` / `vX.Y.Z-beta.N` tags (never a `v*` wildcard: automated `-auto` tags are not restricted by the ruleset);
- `main` and `dev` accept changes through pull requests only, and a tag ruleset limits who can create `v*` tags.

Residual: a collaborator who can merge a reviewed change into `dev` or `main` can still reach the key.

## Media revision validation

`media-validate.yml` runs on `pull_request_target`, so its definition and `scripts/ci/validate_media.py` come from trusted
branches. It reads the pull request's `media` gitlink through the API and fails unless that revision exists and has the
files `src/copy_drawables.gradle.kts` needs. It never checks out or runs pull request content.

It takes effect only after it is on the default branch. Then add `Media validation` as a required status check in the
`dev` and `main` rulesets. Until the target branch requires it, `scripts/ci/guard_media_change.py` fails any
pull request build that changes the `media` pointer, and the integration publisher applies the same rule to the merge commit before posting `Integration CI Gate`.
