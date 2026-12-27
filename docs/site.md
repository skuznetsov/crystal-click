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
have their own search for overloads. To include the crystal-db API, install
the development dependencies in this checkout and pass the adapter's
source directory to the builder.

```sh
shards install
python3 -B scripts/build_sdk_docs.py --db-src lib/db/src
```

Documentation hosts that run `crystal docs` over all of `src/` also load
the optional adapter. After `shards install`, run
`crystal docs --output=build/api` to check that build without writing
generated files into the tracked `docs/` directory. Applications using
only the client or storage APIs do not need to install `db`.

The builder reads the version from `shard.yml`. It compiles the SDK guide
examples without making network calls, generates both references with
`crystal docs` and checks internal links, fragments, search destinations
and source paths. It stages the entire site before replacing an
unchanged generated directory. Choose another output path if you have
edited a previous build. Only build from trusted sources, since some
Crystal distributions omit HTML sanitization.

## Source links

For a clean release build, the builder uses `v<version>` when that tag points
to the current commit. Other checkouts use the full commit ID. The builder
checks linked files against the corresponding Git tree. Push the commit or
tag before publishing a site that links to it on GitHub.

A file that differs from the commit gets a local source page with line anchors
under `sources/`. Building from an unpacked source archive generates these
pages for every linked source file. Keep that directory with the site when
sharing the preview. For a release, use a clean tagged checkout and check
that no local source pages were needed.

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
