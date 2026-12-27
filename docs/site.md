# Building the documentation site

The [published site](https://skuznetsov.github.io/crystal-click/) is static.
It can also be opened from disk. No runtime web service, CDN or analytics
are required. The HTML guides, API references and search index all come
from the same checkout.

## Local preview

Use Python 3.10 or later, Git and the Crystal toolchain from the project
README. The commands below run at the repository root.

```sh
python3 -B -m unittest discover -s scripts -p 'test_sdk*.py'
python3 -B scripts/build_sdk_docs.py --output build/sdk-docs
python3 -m http.server 8000 --bind 127.0.0.1 --directory build/sdk-docs
```

Open [the preview](http://127.0.0.1:8000/). Use the top search button or
Cmd/Ctrl K to find a guide, class or method. The generated references
have their own search for overloads. To include the crystal-db API, use
an installed copy of the optional dependency. Version 0.13.1 was used
for the 0.10.0 site.

```sh
python3 -B scripts/build_sdk_docs.py --db-src /path/to/lib/db/src
```

The builder reads the version from `shard.yml`. It compiles the SDK guide
examples without making network calls, generates both references with
`crystal docs` and checks internal links, fragments, search destinations
and tagged source paths. It stages the entire site before replacing an
unchanged generated directory. Choose another output path if you have
edited a previous build. Only build from trusted sources, since some
Crystal distributions omit HTML sanitization.

## Editing and publishing

- Edit [the client guide](sdk-guide.md), [storage guide](library-guide.md),
  [profile reference](storage-reference.md) and [release notes](../CHANGELOG.md)
  as Markdown. The builder's `REFERENCES` and `TITLES` tables map these files
  and the design documents to stable guide URLs.
- Edit public Crystal doc comments in `src/` for the API pages. The client
  and storage loaders have separate indexes so the SDK coverage audit keeps
  its original scope. Shared types may appear in both indexes.
- Edit `scripts/site/` for the layout, styles, examples and search controls.
  Verify both narrow and wide screens. Check the three example tabs, a
  search for `Client#scalar`, a search for `OfflineCatalog` and the links
  back from each reference.
- For a release, build from the tagged source with the optional adapter.
  Verify the version in the install snippets and the source links. Publish
  only `index.html`, `assets/`, `guides/`, `api/`, `storage/` and an empty
  `.nojekyll` at the root of the separate `gh-pages` branch. Keep generated
  output and the local build manifest out of the source branch.
- Check the public home page, quickstart, both API references and search
  index after Pages finishes. To roll back the site, republish the last
  known good build in a new Pages commit.
