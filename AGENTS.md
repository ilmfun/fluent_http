# fluent_http Maintainer & Release Standards

> **MANDATORY FOR ALL CONTRIBUTORS & DEVELOPERS**
> `fluent_http` is a standalone, open-source (MIT) Dart & Flutter package maintained by **CHERRY SOFTWARES LLC** (`gilos.org` verified publisher on `pub.dev`) and hosted at `https://github.com/ilmfun/fluent_http`.

## 1. Standalone Package Purity

- Keep `fluent_http` 100% independent of any downstream application (such as IlmFun). Never add app-specific URLs, business logic, or private tokens to library code, examples, or tests.
- All native WinHTTP code compiles automatically on Windows x64 and Windows ARM64 via Dart Build Hooks (`hook/build.dart` + `src/winhttp_bridge.cpp`). Keep non-Windows targets completely no-op in `hook/build.dart` so cross-platform Flutter apps can keep `fluent_http` in `dependencies:`.

## 2. Attribution, Ownership & Git Author Identity

- **Exclusive Ownership**: Copyright (c) 2026 CHERRY SOFTWARES LLC (MIT License). Never add third-party tool watermarks, automated-generation banners, or `Co-authored-by:` trailers in source files, comments, docs, release notes, or commit messages.
- **Git Author Identity**: Ensure local git config uses:
  - `user.name = Dr. Otajonov`
  - `user.email = 53808777+otajonogli@users.noreply.github.com`

## 3. Mandatory Release & Upstream Sync Checklist

Whenever fixing a bug or adding a feature to `fluent_http` (including changes discovered while working on IlmFun or other Gilos apps):

1. Implement the fix cleanly in `C:\Users\Otajonov\Desktop\fluent_http` with unit/conformance tests covering the edge case.
2. Bump `version:` in `pubspec.yaml` following SemVer and document changes under the new version heading in `CHANGELOG.md`.
3. Run the full local verification suite:
   ```powershell
   dart pub get
   dart format lib hook test example
   dart analyze --fatal-infos
   dart test -r expanded
   dart pub publish --dry-run
   ```
4. Commit, tag `vX.Y.Z`, and push to GitHub:
   ```powershell
   git add -A
   git commit -m "Release vX.Y.Z: <concise summary>"
   git tag -a vX.Y.Z -m "fluent_http vX.Y.Z"
   git push origin main --follow-tags
   ```
5. Wait for GitHub Actions CI (`windows-latest`) to pass cleanly.
6. Publish to `pub.dev` (published under verified publisher `gilos.org`):
   ```powershell
   dart pub publish --force
   ```
7. Update downstream apps (e.g., `C:\Users\Otajonov\Desktop\ilmfun\pubspec.yaml` -> `fluent_http: ^X.Y.Z`) and run `flutter pub get` so production releases always consume the exact published version.
