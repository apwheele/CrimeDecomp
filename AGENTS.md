# CrimeDecomp agent notes

## Current state

The nine production models (seven offenses plus combined violent and property)
and merged outputs completed successfully on 2026-10-26 from the revised
August 2026 RTCI sample (`crime_202608_1792178186.csv`). No model process
should normally be running. Do not start duplicate fits, and never fit crime
types in parallel.

Production contains 563,592 city-month-offense rows from 547 cities, January
2017 through August 2026. All 547 cities have finite cached coordinates. The
paper reports only the seven offenses (439,012 rows); the app shows all nine. `src/validate_outputs.R` independently
reloads every saved model and verifies convergence, the Hessian, run signatures,
finite components, and equality between the reconstructed linear predictor and
`predict(fit, type = "link")`.

## Production model

Each crime is an ordinary aggregated-binomial `glmmTMB` model. Zeros are valid;
there is no beta-binomial response, continuity correction, or constructed
stabilized probability. The fixed portion is a global intercept, a five-column
natural cubic spline trend, and three sine/cosine harmonic pairs for annual
seasonality. Random terms are:

- `(1 | city_id)`: city intercept;
- `(1 | time_period)`: one common effect for all cities in a calendar month;
- `homdiag(... | city_trend_group)`: city-varying coefficients on the same five
  trend basis columns;
- `homdiag(... | city_season_group)`: city-varying coefficients on the same six
  seasonal basis columns;
- `(1 | cell_id)`: observation-level city/offense/month effect for
  extra-binomial variation.

The deterministic spline knots, boundary knots, and harmonic count are stored
in the `rtci_basis_spec` attribute of every fitted object. Preserve that
attribute when doing intervals, new predictions, or forecasts.

## Observed production resources

The validated WSL production fits ran strictly one crime at a time. Individual
wall times were 2:53--3:43 and peak resident memory was 4.36--4.45 GB. All seven
fits took about 24 minutes, followed by a 1:14 merge. The complete models are
about 131--133 MB each. These observed values supersede the old `gamm4`
estimates that required more than 20 GB.

## Starting or resuming under WSL

From the repository root in PowerShell, first check that no duplicate is active:

```powershell
wsl -d Ubuntu -- bash --noprofile --norc -c "ps -eo pid,ppid,etimes,time,pcpu,pmem,rss,stat,cmd | grep -E '[R]script|[/ ]R |run_models_sequential' || true"
```

Then run the instrumented sequential workflow:

```powershell
wsl -d Ubuntu -- bash -lc "cd '/mnt/d/Dropbox/Dropbox/PublicCode_Git/CrimeDecomp' && export RUN_LOG=src/data/model/sequential-glmmtmb-run.log FAILURE_LOG=src/data/model/sequential-glmmtmb-failure.log && exec bash src/run_models_sequential.sh"
```

The runner processes murder, rape, robbery, assault, burglary, theft, then
motor. Valid checkpoints are reused automatically. Each fit is atomically
saved and reload-verified before the next process starts. The final WSL merge
uses `--render-report=false`; render the paper with Windows Quarto afterward.

Useful progress checks are:

```powershell
Get-Content src/data/model/sequential-glmmtmb-run.log -Tail 50
Get-ChildItem src/data/model/models,src/data/model/parts -Filter '*.rds' -File
wsl -d Ubuntu -- bash -lc "cd '/mnt/d/Dropbox/Dropbox/PublicCode_Git/CrimeDecomp' && Rscript src/validate_outputs.R"
```

## Authoritative outputs

- Models: `src/data/model/models/<crime>_glmmtmb.rds`
- Reload-verified checkpoints: `src/data/model/parts/<crime>.rds`
- Merged decomposition: `src/data/model/decomposition.csv`
- App partitions: `src/data/app/decomposition_<crime>.csv`
- Global/city summaries: `src/data/model/` and `src/data/app/`
- Metadata and exact formulas: `src/data/model/model_metadata.json`
- Exact paper comparison components and approximate conditional interval bounds:
  `src/data/model/city_component_examples.csv`
- Latest-month residual outlier conditional standard errors:
  `src/data/model/latest_residual_se.csv`
- City trend ranking: `src/data/model/city_trend_deviations.csv`
- City seasonal ranking: `src/data/model/city_seasonal_deviations.csv`
- All-city app curves: `src/data/app/city_trends_<crime>.csv` and
  `src/data/app/city_seasons_<crime>.csv`
- Paper source: `paper.qmd`
- Final paper: `paper.pdf`
- Upload-ready Word paper with embedded figures: `paper.docx`

The model/output directories are Git-ignored because the fitted objects and
generated CSVs are large. Do not add them to Git.

## Paper and app workflow

Render PDF, Word, and Markdown with:

```powershell
conda run --no-capture-output -n r2026 quarto render paper.qmd --to all
```

The same build writes `paper.docx` with embedded figures, plus `paper.md` and
its persistent PNG assets under `output/markdown/images/`.

At the start of each render, `paper.qmd` calls
`src/ensure_outputs_current.R`. It checks the upstream RTCI file revisions and
the local model signature. A changed input invokes the WSL sequential runner,
which holds an exclusive lock, fits crimes one at a time, merges outputs, and
runs `src/validate_outputs.R` before Quarto continues. Valid checkpoints are
reused. Set `RTCI_SKIP_UPDATE_CHECK=true` only for an intentional offline render;
this skips the network check but not the local signature check.

The paper uses the exact theme stored in `ggplot_theme.txt`. Small-multiple
plots have no plot-level title and occupy one page each. The final PDF must be
rasterized and visually checked after any paper or plotting change.
`src/build_city_examples.R` regenerates the Philadelphia trend/season/residual
comparison, the within-offense trend and seasonal outlier rankings, their paper
examples, and the all-city curve files used by the app.
The paper example CSV includes `city_trend_se`, `city_season_se`, and lower/upper
95% pointwise bounds. These propagate the diagonal conditional coefficient
variances returned by `ranef(..., condVar = TRUE)` through centered bases. They
condition on the global curve and variance parameters and are not simultaneous
bands.
The main non-stacked merge invokes it automatically before rendering.

Start the app directly from the repository root:

```powershell
python src/serve_app.py
```

The helper serves `src/` and opens `http://localhost:8000/`, which redirects to
`/app/` so the UI can load its sibling data directory. The app also supports
`#overview`, `#city`, and `#all-cities`. City detail filters cities by state;
its component panels compare city and US-wide trend, season, and residuals in
the same form as the paper's Philadelphia example. The residual comparison is
`time_effect_logit` versus `time_effect_logit + overdispersion_logit`.
The all-city page loads crime-specific trend and seasonal curve files generated
by `src/build_city_examples.R` and uses the partitioned decomposition to plot
the observation-level city-month residual `overdispersion_logit` around zero.
The redirect is implemented by the server, so a root `index.html` is
unnecessary.

## RTCI refresh, paper release, and GitHub Pages deployment

The RTCI (now the Crime Index) stopped publishing monthly samples to GitHub
after June 2026. `src/sync_latest_data.R` takes the newest crime sample linked
from <https://crimeindex.org/download> (S3 files; the bucket cannot be listed,
so the page is read). Each sample is the full history, revised; a new file
that starts later or ends earlier than the current one is refused. The modeled
cities (`sample == 1`) change every month: agencies with a late latest month
drop out until they catch up, and new agencies join. New agencies are named
from `cde_populations.csv` in AH-Datalytics/cde-population; missing
coordinates are a warning, not an error. See `src/README.md`.

Run R from PowerShell, not Git Bash: Git Bash's DLLs on `PATH` stop `readr`
(via `tzdb`) and `testthat` from loading in the `r2026` environment.

The weekly scheduled release ("CrimeDecomp Weekly Release", Mondays 9:00,
`src/run_scheduled_release.ps1`) requires tracked files to be unchanged and
`main` to match `origin/main`. Untracked files already present are left alone
unless they sit in the paths it commits. Its log is
`src/data/model/scheduled-release.log`; failures are written there. It checks
upstream first and skips the render, validation, and commit when there is no
new RTCI data, the model outputs are current, and no paper source changed
since `paper.md` was last committed (an FBI name-list update alone is
committed as "Record upstream file revisions"). It only commits re-rendered
`paper.pdf`/`paper.docx` along with a real change (they embed timestamps). Each run emails its result (updated, no update, or failed
with `scheduled-release-last-run.log` attached) via `src/release_mail.ps1`,
which needs a one-time `powershell -ExecutionPolicy Bypass -File
src\release_mail.ps1 -Setup` to store the Titan mailbox password (DPAPI, in
`%LOCALAPPDATA%\CrimeDecomp`); that also sets SynthRTCI's `SMTP_PASSWORD`
secret. A missing password only logs a warning.

When the upstream RTCI data changes, use this order from the repository root.
It keeps the paper, the ignored app CSVs, `main`, and the published site tied to
the same validated model run.

1. Use the WSL process check above and confirm that no model runner or crime fit
   is already active. Never start a second fit. Do not fit crimes in parallel.
2. Run the normal Windows render:

   ```powershell
   conda run --no-capture-output -n r2026 quarto render paper.qmd --to all
   ```

   Do not set `RTCI_SKIP_UPDATE_CHECK` for a real refresh. The render invokes
   `src/ensure_outputs_current.R`; changed RTCI inputs trigger the locked WSL
   sequential runner, checkpoint validation, the non-stacked merge,
   `src/validate_outputs.R`, and then the PDF, Word, and Markdown renders.
3. Confirm that Quarto exited successfully. Reload validation can also be run
   explicitly with:

   ```powershell
   wsl -d Ubuntu -- bash -lc "cd '/mnt/d/Dropbox/Dropbox/PublicCode_Git/CrimeDecomp' && Rscript src/validate_outputs.R"
   ```

   Rasterize every page of `paper.pdf` and inspect the page images. Treat the
   known MiKTeX `pdfcrop`/Perl messages as nonfatal only when Quarto returned
   success and the rendered pages are correct. Start `python src/serve_app.py`
   and smoke-test the overview, city, and all-city pages against the refreshed
   local CSVs.
4. Review the changes, then commit the refreshed tracked RTCI inputs, paper
   outputs, Markdown image assets, and any code or documentation changes. Do
   not force-add `src/data/model/` or `src/data/app/*.csv`; those outputs remain
   ignored. Push the completed commit to `main` before publishing the site:

   ```powershell
   git push origin main
   ```

5. Deploy the browser app and all 30 required partitioned/generated CSVs with
   the deployment script stored on `main`:

   ```powershell
   powershell -ExecutionPolicy Bypass -File src/deploy_github_pages.ps1
   ```

   The script refuses to deploy unless the checked-out branch is `main`, the
   tracked app source is clean, and local `main` exactly matches
   `origin/main`. It builds the site in an isolated temporary directory under
   the process temp path (outside the repository), replaces the site bundle on
   `gh-pages`, commits it, pushes it, and verifies the remote commit.
   It publishes the crime-partitioned decomposition files, not the unused
   164 MB combined `decomposition.csv`, and never publishes fitted models.
6. Verify the deployment without changing either branch:

   ```powershell
   powershell -ExecutionPolicy Bypass -File src/deploy_github_pages.ps1 -CheckOnly
   ```

   A successful check means the deployed file contents match the local app
   bundle and `deployment.json` records the current `main` commit plus SHA-256
   hashes for every published source file. Finally load
   `https://apwheele.github.io/CrimeDecomp/` and exercise the three app pages.

## Known issues and history

- The original full `mgcv`/`gamm4` factor-smooth model worked on reduced data,
  but Linux exceeded 20 GB and Windows repeatedly crashed in `Matrix.dll`.
  The paper documents this attempt. The production low-rank random-coefficient
  representation retains global and city-varying trend/season terms while
  avoiding that computational failure.
- Windows Quarto renders the PDF successfully, but MiKTeX prints nonfatal
  `pdfcrop` warnings because Perl is not installed. Confirm the Quarto exit code
  and inspect the PDF; do not treat those warnings alone as a failed render.
- WSL may print `Failed to translate 'G:\CrimScraper'` because of a stale Windows
  PATH entry. It did not affect any validated fit.
- With `core.autocrlf=true`, Git warns when a changed working-tree file uses
  LF and checkout would rewrite it as CRLF. The 2026-10-26 weekly release
  treated that stderr notice as an unexpected path and committed nothing.
  `src/native_command.ps1` keeps stderr out of parsed Git output, and
  `src/data/raw/*.csv` is marked `eol=lf` in `.gitattributes`. The notice can
  still appear in the log. It is not a changed file.
- GitHub Pages deployment previously created a worktree under
  `tmp/github-pages-deploy-*`. Because this checkout lives in Dropbox, the
  worktree files and `.git/worktrees/<name>/index` were synced, and Windows
  Git failed with `Unable to write new index file` during `git rm`. Staging
  now uses a standalone temporary repository under the process temp directory.
  The deploy script also removes leftover `tmp/github-pages-deploy-*`
  worktrees from the old mechanism.
- Do not request `predict(..., cov.fit = TRUE)` for city/global contrasts on a
  full saved model. `glmmTMB` attempts covariance calculations over the complete
  random-effect system and exhausted the WSL session in testing. The saved
  `ranef(..., condVar = TRUE)` output provides diagonal conditional variances;
  use clearly labeled diagonal pointwise bands or a parametric bootstrap instead.
- Model coordinates remain cached in `src/data/raw/agency_metadata.csv`, with
  manual overrides in `src/data/raw/agency_coordinate_overrides.csv`, although
  the current app no longer has a map page.
- Serve the app over HTTP. Opening `src/app/index.html` directly will not allow
  the browser to fetch its CSV files reliably.

## Repository safety

The worktree contains user and task changes. Preserve unrelated modifications,
especially the user-owned deletion of `Prompt.txt`. Do not use destructive Git
commands, and do not commit or push unless the user explicitly requests it.


## Other info

Google scholar profile https://scholar.google.com/citations?user=iNNqtgwAAAAJ&hl=en
