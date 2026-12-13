# htmx, vendored

The server serves these files at `/_tagline/htmx/<version>/<file>`
(ADR-0010), where `<version>` is the htmx version. They are the minified
builds from the npm packages, unchanged. Licence: 0BSD for all three, in
[LICENSE](LICENSE), [LICENSE-sse](LICENSE-sse) and [LICENSE-ws](LICENSE-ws).

| File | npm package | Package file |
| --- | --- | --- |
| `htmx.min.js` | `htmx.org@2.0.11` | `dist/htmx.min.js` |
| `sse.min.js` | `htmx-ext-sse@2.2.4` | `dist/sse.min.js` |
| `ws.min.js` | `htmx-ext-ws@2.0.4` | `dist/ws.min.js` |

Package integrity:

- `htmx.org@2.0.11`: `sha512-Thx/WtpeOQqSrqBCw/A1cwGJGg4UrVa3+sW0GmrM3p4gJgO89ecH4qtbnyzDDWFvBTqjnIMCgELTNt636dtamA==`
- `htmx-ext-sse@2.2.4`: `sha512-LJmxVhykyflBWgh5PvbRidcyuqMHlgfajmmzumvKctv9puvsufeH6OaejSMZTNTnEI8O2wXXn4ZZtBdpEMqmEQ==`
- `htmx-ext-ws@2.0.4`: `sha512-LnOpFRL/2hInhdKl/9N0OJsb4GYQ5/teUdTHNZYY9ytYdxYEqjfLEe0MWgF3ODjfwGJRb4E95igAbU66te48ZA==`

SHA-256 of the files (a test checks them):

- sha256 `htmx.min.js`: `d6fdc75f204e6bdefa99b69bf1e6d4ac69b8a364f77929f45c13476b4000f717`
- sha256 `sse.min.js`: `98a46496de0c3605fbffdce9167ba427bdd9553184f83f149c261891a92c0136`
- sha256 `ws.min.js`: `896afc2936ded7a56373edf16ce75b0fe9bf49c03d1f55aee9baa94cb87c8d3e`

To upgrade, replace the three files and licences with those of the new
packages (`npm pack <package>@<version>`), set `version` in
`functions/src/htmx_assets.zig`, update this file, and run the tests. The
version is part of the URL and responses are cached for a year, so a new
version must change it.
