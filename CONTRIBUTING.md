Contributing to inject-browser-sdk
==================================
Pull requests for bug fixes are welcome.

Before submitting new features or changes to current functionality, [open an
issue](https://github.com/DataDog/inject-browser-sdk/issues/new) and discuss your
ideas or propose the changes you wish to make. After a resolution is reached, a
PR can be submitted for review.

## Pull request titles

Pull requests are squash-merged, so the title becomes the commit on `main` and
the input to release-please. Titles must follow Conventional Commits, as
checked by `.github/workflows/pr-title.yml`:

```text
type(optional-scope)!: short description
```

Allowed types are `feat`, `fix`, `perf`, `deps`, `docs`, `refactor`, `test`,
`build`, `ci`, `chore` and `revert`. `feat` cuts a minor release; `fix`,
`perf`, `deps` and `revert` a patch release; use `!` or a `BREAKING CHANGE:`
footer for a major one. `docs`, `refactor`, `test`, `build`, `ci` and `chore`
are left out of the changelog and never cut a release on their own. Only
changes outside `installer/`, `cmd/` and `fuzz/` count towards an IIS release.

## Releases

Merging the release-please PR releases the IIS injector. See
[injector_IIS/README.md](injector_IIS/README.md#releases).

## Injector tests and fuzzing

`cargo test` runs the injector's corpus tests (`lib/inject-browser-sdk/tests/injection.rs`) over
generated documents, none stored as files: real-world shaped fixtures written as the output they
must produce, the markup fuzzing once found handled wrongly, reduced and written the same way
(`tests/harness/fixtures.rs`), and random markup. Each runs as a single chunk and as random
chunkings, and is checked against two oracles for where the snippet goes:
[lol_html](https://github.com/cloudflare/lol-html), which predicts its position
(`tests/harness/oracle.rs`), and [html5ever](https://github.com/servo/html5ever), a spec-compliant
tree builder, on whose trees of the document and the output, the snippet a
`<script data-dd-probe>`, the injection must have properties of its own (`tree_verdict` in
`tests/harness/input.rs`): the snippet parses as one `<script>`, in the head, behind the metas it
must follow, and nothing else changes. A failure prints its `SEED`:

```bash
SEED=<seed> cargo test -p inject-browser-sdk --test injection   # replay a failing run
CHUNK_SIZE=7 cargo test -p inject-browser-sdk --test injection  # fixed-size chunks instead
```

The fuzz targets (`fuzz/`) need a nightly toolchain and `cargo install cargo-fuzz`. They start from
the fixtures and regressions, written out as seed files first:

```bash
FUZZ_SEEDS_DIR=$PWD/fuzz/seeds cargo test -p inject-browser-sdk --test injection write_fuzz_seeds
cd fuzz
mkdir -p corpus/oracle_differential
cargo +nightly fuzz run oracle_differential corpus/oracle_differential seeds -- \
  -dict=dictionaries/html.dict -max_len=12288
```

libFuzzer writes the inputs it generates into the first directory and only reads the others;
`corpus/` and `seeds/` are ignored by git. `tree_oracle` (html5ever, same input format),
`chunking_invariance`, `injector_c_api` and `fuzz-html-scanner` run the same way, and
`.github/workflows/fuzz.yml` runs each for a minute nightly. Once an input a fuzzer finds handled
wrongly (its `artifacts/` crash file) is fixed, reduce it to the construct at fault and add it to
`regressions()` with the output it must produce. A deliberate difference from lol_html belongs in
`tests/harness/oracle.rs` as an `Exception`; html5ever's properties allow none.

Crash files and corpora also replay in a real browser, `chrome-headless-shell`, which checks the
same properties on Chrome's trees and html5ever's trees against Chrome's
(`tools/browser-oracle/check.py`; nightly, the `browser-oracle` job does it). From the repository
root:

```bash
uv run --with playwright==1.64.1 playwright install --only-shell chromium   # once
uv run tools/browser-oracle/check.py fuzz/seeds fuzz/artifacts/tree_oracle fuzz/corpus/tree_oracle
uv run tools/browser-oracle/check.py --raw page.html   # documents, under every strategy
```

Without Chrome, the `oracle_dump` test replays inputs through html5ever's checks alone, reporting
every failure rather than the first:

```bash
ORACLE_DUMP_INPUT=fuzz/artifacts/tree_oracle cargo test -p inject-browser-sdk --test injection \
  oracle_dump -- --nocapture
```

## Parser proofs

On x86-64 Linux, install the tools pinned in `.github/workflows/parser-proofs.yml` and run
`make verify-parser`. Keep running the corpus, split-point and browser-oracle tests too.

- `make verify-parser-anneal` checks the Lean proofs against the Rust MIR of 16 FSM gates and
  transitions (`lib/inject-browser-sdk/proof/`) and six scalar first-match and skip functions
  (`proof_byte_search/`). `RUSTFLAGS='--cfg anneal' cargo test -p inject-browser-sdk` selects
  the scalar functions in the parser as well.
- `make verify-parser-kani` checks production Rust, including SSE2, with unwinding assertions
  enabled. The `unbounded_` group uses induction rather than unwinding the document. The remaining
  bounds are for fixed buffers, primitive operations and the `head_` and `prescan_` regression cases.

### From a SIMD block to a silent skip

On x86-64 with SSE2, `Run::prefix` uses `memchr`'s SSE2 searchers on whole 16-byte blocks and
checks tail bytes individually. The block size is not a document or chunk limit. Fixing the
backend avoids relying on runtime dispatch, but can be slower than a whole-slice `memchr` call
on long runs. `Run::stops` also handles whitespace, long names and attribute delimiters. The
encoding search shares this driver.

1. `search_block_` checks the real one- and two-needle searches and the three comment delimiters
   at every alignment modulo 16. `Run::block_result` checks the `Option` and calls `first_match`:
   the result is in bounds, stops on a delimiter or at the end, and rules out a match at an
   arbitrary earlier **probe**. `search_block_contract_matches_anneal` runs the same Rust
   `skip_to`, `skip_to2` and `skip_to3` bodies verified by Anneal. It checks their answers at
   arbitrary probes and compares the block model against them at the scalar answer. This probe
   suffices: a shorter candidate stops before the first delimiter, a longer one skips it. Lean
   checks the same uniqueness law for every slice as part of `silentSkip` (`firstMatchProbe`).
2. `unbounded_prefix` uses Kani's loop invariants on the production block and tail loops. Before
   each iteration, the cursor is in bounds and a probe behind the cursor has not matched. The
   harness makes the probe arbitrary. The block model checks the call's preconditions and uses
   `block_result` at the block-relative probe. Each continuing iteration advances by 16 or 1;
   every return must satisfy `first_match`. A cover check exercises a vectorized result beyond
   byte 47. Slices must have non-wrapping addresses in CBMC's pointer model (`--object-bits 10`
   leaves 54 offset bits); document offsets must fit `usize`.
3. `unbounded_skip_matches_steps` uses that same predicate at each consumed index. Its invariant
   equates the entire tokenizer and cursor after repeated `step_token` calls with `advance` from
   the original state. Each byte before the delimiter must emit no event. This checks the Rust
   instance of the induction in Lean's `silentSkip` independently; Kani does not import a Lean
   theorem or assume that a separately handwritten tokenizer model describes Rust.

### Parser loops

`parser_loop!` expands to a normal `while` in production. In the induction harnesses only, Kani
stubs `inductive` to true. The macro checks the invariant at entry, replaces the listed mutable
state with arbitrary typed values satisfying it, and executes the real guard and body. At the
back edge it checks the invariant and strict progress **before** cutting that path. Guard-false,
`break` and `return` paths go through the caller's postconditions. Keep the list of modified
fields complete when changing a loop; this proof rule and the contract stubs are trusted glue.

The event floor is the earliest position that pending markup or a character reference can report,
otherwise the cursor. `TokenEvent::fits` bounds events by consecutive floors, allowing a broken
split BOM to report text at zero in head-scan mode. `Cursor::returns` accounts for free whitespace
and template depth. Only a start-tag name at `>` can leave the cursor in place, and it must set
`name_checked`. The scanner therefore measures progress by `2 * index + name_checked`.

- `token_` checks initialization, arbitrary single-byte steps, fixed buffers and fast updates.
  `unbounded_fast_paths` uses only the bound on prefix length to check the name and attribute
  loops. `unbounded_next_event` combines the fast-path and step postconditions in all modes.
- `unbounded_scanner`, `unbounded_walk` and `unbounded_prescan` consume that same `next_event`
  postcondition. They check chunk accounting, placement and slice bounds, including the walk's
  `WALK_LIMIT`. `event_` checks individual decisions including AMP rejection and body recovery.

These are compositional safety and progress proofs, not an end-to-end HTML correctness theorem.
The walk and prescan permit arbitrary answers from the metadata and encoding predicates they call.
Other architectures and SIMD dispatch paths are not verified by the SSE2 harnesses. The test
`bulk_matches_byte_steps_at_every_split` compares complete events and tokenizer states without
proof stubs in all three modes.

## Linting

Requires Docker. Install pre-commit hooks with [uv](https://docs.astral.sh/uv/):

```bash
GIT_CONFIG_GLOBAL=/dev/null uv tool run pre-commit install
GIT_CONFIG_GLOBAL=/dev/null uv tool run pre-commit install --hook-type pre-push
```

This sets up:
- **commit**: `clang-format` auto-fixes C/C++ formatting (only on `.cpp`/`.h`/`.c` changes)
- **push**: formatting check + `clang-tidy` static analysis (~50s, only on `.cpp`/`.h`/`.c` changes)

You can also run manually:

```bash
make format          # auto-fix C/C++ formatting
make lint            # check formatting (no changes) + clang-tidy
make lint-fix        # auto-fix formatting + clang-tidy --fix
make lint-configure  # rebuild compile_commands.json (after adding/removing files)
```

For detailed build instructions for specific modules, see their respective README files:

- [NGINX/httpd installer](installer/README.md)
- [IIS Module](injector_IIS/README.md)

## Third-party license attribution

Install the scanner in a Python 3.11+ virtual environment:

```bash
python3 -m venv .cache/license-venv
. .cache/license-venv/bin/activate
pip install -r licenses/requirements.txt
make license-update
make license-check
```

On macOS, ScanCode also needs libmagic (`brew install libmagic`).
On Debian/Ubuntu, install `libmagic1` and `libarchive13`.

The license CI job scans every tracked file, including files ignored by Git,
and checks all resolved Rust dependencies from `cargo metadata --locked
--all-features`. It includes build/test dependencies and every target platform.
Source notices and Rust license files provide copyright attribution; when a
crate has no notices, its Cargo authors are used, falling back to the crate's
contributors as in Datadog's Rust license tool.

Register copied third-party source and its license file in
`licenses/source-files.json`. New foreign notices or non-Apache licenses in
unregistered files fail the check. Other language dependencies are maintained
in `licenses/manual.csv`; generation preserves those entries. Commit the
updated `LICENSE-3rdparty.csv` after changing dependencies or source notices.
The registry also records expected detections for first-party EULA text and
synthetic test data; changes to those detections require another review.
Attribution inventories and npm lockfile license metadata are scanned as data,
rather than treated as copied source. This check does not resolve or update
the non-Rust dependency graphs.
The scanner checks declared notices; it cannot establish the provenance of
unmarked copied code.

For a transition period, `scripts/license.py --licenses-script PATH` still emits
CSV on stdout, with a deprecation warning on stderr. The old external script is
no longer executed. Existing imports of `scripts/license_tools.py` also remain
available as deprecated compatibility helpers; the new checker does not use them.

## Code complexity

GitLab runs advisory LM-CC jobs on branch pushes.
They score the repository's supported source files, cache
unchanged results, and compare each PR with its merge base with the target
branch. Default-branch pipelines produce a baseline. All LM-CC jobs allow
failure; scores do not gate merges.

The `llm-cc-analyze` child pipeline's `comparison-aggregate` job publishes
`report.md`, `report.json`, `baseline.md`, and `baseline.json` under
`comparison/report/`, retained for 30 days. PR comments summarize the changes
and link to the full report and worker logs. PR discovery requires
`.github/chainguard/self.gitlab.branch-automation.sts.yaml` on the default
branch; this read-only policy is already installed on `main`.

[Selection rules](.llm-cc/rules.json) cover Rust, Go, C/C++, and Python across
the core library, FFI, CLIs, IIS module, installer, tests, fuzz targets, and
build/release tooling. IIS `.h` files and `version.cpp.in` are parsed as C++.
Runtime, tests, and tooling have separate totals. Dependencies, generated
outputs, and the copied Microsoft IIS interface reference are excluded.
Shell, PowerShell, batch, CMake, HTML, and configuration files are outside the
scorer's supported languages; they do not contribute to the totals.

The immutable template include in `.gitlab-ci.yml` pins the shared tool,
model, images, and scoring settings together. It currently uses LM-CC 0.5.0,
DeepSeek-Coder-V2-Lite-Base Q6_K, a 32K context, structural hierarchy, and
the model's calibrated entropy threshold. Compare measurements made with the
same profile. Raw LM-CC grows with code length; use scores and hotspots to
guide review alongside tests and maintainability.

For a local comparison with a cached model and matching CUDA backend:

```bash
llm-cc compare run --target origin/main \
  --default-rules .llm-cc/rules.json \
  --model /path/to/DeepSeek-Coder-V2-Lite-Base-Q6_K.gguf \
  --backend cuda --gpu-layers -1 --context 32768 --batch-size 256 \
  --entropy-reduction device --flash-attn on --kv-cache-type q8_0 \
  --kv-offload on --hierarchy structural --tau 0.586 --alpha 0.8 \
  --output-dir .cache/llm-cc-comparison
```

`compare run` measures committed revisions and uses the target commit's rules;
`--default-rules` supplies this repository's rules before they exist on the
target branch. Read `.cache/llm-cc-comparison/report.md` after a successful
exit. The model path must point to the cached weights. Local builds have a
different scorer fingerprint from the pinned CI images; CI reports provide
the shared tracking baseline.
