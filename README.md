# GitHub Repo Viewer for Nextpad++ (macOS)

macOS port of [GitHubRepoViewer](https://github.com/ufoptg/GitHubRepoViewer)
(AGPL-3.0), extended with an **Issues view**. One docked panel, two views:

- **Repositories** — every GitHub repository your token can access, as a lazy
  tree. Expand a repo to browse it, double-click a file to open it in
  Nextpad++, edit, and save — the save is committed back to the repository's
  default branch through the GitHub Contents API. No clone, no git binary.
- **Issues** — all open issues of the organizations (or users) you configure,
  grouped by repository, with GitHub-colored labels, comment counts and
  relative ages. Double-click an issue to open it in the browser.

## Use

1. **Plugins > GitHub Repo Viewer > Settings…** — paste a Personal Access
   Token (classic: `repo` scope; fine-grained: Contents read & write, plus
   Issues read). The token is stored in the **macOS Keychain**, never in a
   file. For the Issues view, list organizations/users, comma-separated.
2. **Plugins > GitHub Repo Viewer > Show GitHub Panel** — the panel docks
   beside the editor; move it with the title-bar dock buttons and the side
   is remembered. The `Repositories | Issues` switch at the top selects the view;
   the filter box narrows either one. ⟳ refetches, ⚙ opens Settings.
3. Double-click a file to open it. On save, the plugin asks before pushing
   (disable the question in Settings, or tick "Always push" in the dialog).
   Each save is one commit on the repo's default branch.

Filter text, the active view, expanded repositories, collapsed issue groups,
the organizations list and the sort order all persist across restarts.

### Notes / limits

- Text files up to 1 MB (a GitHub Contents API limit). Larger or binary files
  show a message instead of opening.
- The Issues view lists up to 1000 open issues per organization (a GitHub
  Search API limit; the status line says when results are truncated).
- If a push fails with a conflict (the file changed on GitHub since it was
  opened), reopen the file from the panel and re-apply the edit.
- Downloaded files are cached under
  `…/plugins/Config/GitHubRepoViewer/cache/owner/repo/branch/…`, so
  extensions and syntax highlighting are preserved. Cached files remember
  their GitHub origin across restarts: saving one later still offers to push.
- `"apiBase"` in `settings.json` points the plugin at a GitHub Enterprise
  instance (`https://host/api/v3`).
- A token pasted into `settings.json` as `"token"` is adopted into the
  Keychain on the next launch and removed from the file.

## Port notes

- The Windows original (a single `main.cpp`, WinHTTP + Win32 tree view) does
  synchronous HTTP on the UI thread; this port is fully async (NSURLSession),
  so the editor never blocks on the network.
- Deliberate divergences from the Windows plugin: Keychain token storage
  (Windows: plaintext ini), a confirmation before each push (Windows pushes
  silently and alerts after), the Issues view, and persistent file→repo
  mappings (Windows forgets them on restart).
- Dev-build caveat: an ad-hoc-signed host build gets a fresh code identity on
  every rebuild, so macOS may re-ask for Keychain access after rebuilding.
  The released, Developer ID-signed app has a stable identity.

## Build

```
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --target GitHubRepoViewer
```

Requires the Nextpad++ macOS source tree at `../../notepad-plus-plus-macos`
(headers only). Install: copy `build/GitHubRepoViewer.dylib` to
`~/Library/Application Support/Nextpad++/plugins/GitHubRepoViewer/`.

Logic tests: `cmake --build build --target core_test && ./build/core_test`.

Debug trace: set the environment variable `GHRV_NPP_TRACE` to a file path
(e.g. `launchctl setenv GHRV_NPP_TRACE /tmp/ghrv.log` before launch) to log
fetches, opens, pushes and panel events.

## License

AGPL-3.0, inherited from the upstream project.
