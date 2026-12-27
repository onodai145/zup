# Embedded UI assets

| File | Origin |
|---|---|
| `pico.min.css` | Pico CSS 2.1.1 (MIT), from the npm package `@picocss/pico@2.1.1` (`package/css/pico.min.css`). License: `pico.LICENSE.md`. |
| `app.css`, `upload.js`, `calendar.js`, `favicon.svg` | zup's own (AGPL-3.0-only, like the rest of the repository). |

Fixed values of the vendored file (check them again whenever it is replaced):

- tarball: `https://registry.npmjs.org/@picocss/pico/-/pico-2.1.1.tgz`
- tarball SHA-1 (npm `shasum`): `f2c4573b0332758b6d9c3caf4ee8b24cf3819f8e`
- tarball integrity (npm): `sha512-kIDugA7Ps4U+2BHxiNHmvgPIQDWPDU4IeU6TNRdvXQM1uZX+FibqDQT2xUOnnO2yq/LUHcwnGlu1hvf4KfXnMg==`
- `pico.min.css` SHA-256: `fbc9a63fc9fc9f72d12fd7fc9806e11fa9f77ae4f9cad146b27003a1119ba3db`

To update: fetch the new tarball into a fresh empty directory, verify it against the registry metadata
(`npm view @picocss/pico@<version> dist`), extract only `css/pico.min.css` and `LICENSE.md`, replace the files here,
update this table, and check in a browser that the pages show no Content-Security-Policy violation
(`img-src data:` is needed for the icons inside the stylesheet).
