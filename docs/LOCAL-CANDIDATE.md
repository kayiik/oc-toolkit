# Local candidate recipe

Create a clean local candidate from manifest-declared source assets plus these
root/docs extras: `install.ps1`, `uninstall.ps1`, `VERSION`,
`package-files.json`, `README.md`, `docs/OPERATOR-GUIDE.md`,
`docs/LOCAL-CANDIDATE.md`, `docs/PROTOCOL.md`, and `docs/MCP.md`. Exclude
`.coordination`, real profiles/configuration (including checkout `mcp/config.json`),
logs, credentials, hook trust and session data.

Run from an approved checkout; this recipe creates only a local staging folder
and archive. It does not publish or install anything.

```powershell
$root = (Resolve-Path '.').Path
$manifest = Get-Content -Raw (Join-Path $root 'package-files.json') | ConvertFrom-Json
$stage = Join-Path ([IO.Path]::GetTempPath()) ('coordination-toolkit-candidate-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($stage) | Out-Null
$extras = @('install.ps1','uninstall.ps1','VERSION','package-files.json','README.md','docs/OPERATOR-GUIDE.md','docs/LOCAL-CANDIDATE.md','docs/PROTOCOL.md','docs/MCP.md')
foreach($relative in @($manifest.files.source) + $extras | Select-Object -Unique) {
  if($relative -match '(^|/)(\.coordination|\.git)(/|$)'){throw "Excluded source: $relative"}
  $source = Join-Path $root $relative
  if(-not(Test-Path -LiteralPath $source -PathType Leaf)){throw "Missing source: $relative"}
  $target = Join-Path $stage $relative
  [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
  [IO.File]::Copy($source,$target,$false)
}
$zip = "$stage.zip"
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($stage,$zip,[IO.Compression.CompressionLevel]::Optimal,$false)
[pscustomobject]@{ stage=$stage; zip=$zip; sha256=(Get-FileHash -Algorithm SHA256 $zip).Hash }
```

The driver/operator may use the archive's real `install.ps1` and `uninstall.ps1`
in disposable targets. No archive is evidence of a release until its target
installation and stated qualification gates are reviewed.
