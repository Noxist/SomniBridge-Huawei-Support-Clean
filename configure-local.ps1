param([switch] $Dummy)

$ErrorActionPreference = 'Stop'
$relative = 'entry/src/main/ets/common/LocalConfig.ets'
Push-Location -LiteralPath $PSScriptRoot
try {
    git check-ignore --quiet -- $relative
    if ($LASTEXITCODE -ne 0) { throw 'LocalConfig.ets must be ignored and untracked.' }

    $target = Join-Path $PSScriptRoot $relative
    $example = Join-Path $PSScriptRoot 'entry/src/main/ets/common/LocalConfig.example.ets'
    if ($Dummy) {
        if (-not (Test-Path -LiteralPath $target)) { Copy-Item -LiteralPath $example -Destination $target }
        return
    }

    $hook = git rev-parse --git-path hooks/pre-commit
    if ($LASTEXITCODE -ne 0) { throw 'Could not resolve the Git pre-commit hook path.' }
    $hookPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($hook)
    $guard = Join-Path $PSScriptRoot 'tools/check-staged-signing.sh'
    if (-not (Test-Path -LiteralPath $hookPath)) {
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($hookPath))
        Copy-Item -LiteralPath $guard -Destination $hookPath
        if ($env:OS -ne 'Windows_NT') {
            chmod +x -- $hookPath
            if ($LASTEXITCODE -ne 0) { throw 'Could not enable the local pre-commit hook.' }
        }
    } elseif ((Get-FileHash -LiteralPath $hookPath).Hash -ne (Get-FileHash -LiteralPath $guard).Hash) {
        Write-Warning 'Existing pre-commit hook preserved. Run sh tools/check-staged-signing.sh before committing.'
    }

    $secret = Read-Host 'Home Assistant access token' -AsSecureString
    $pointer = [IntPtr]::Zero
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secret)
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        if ([string]::IsNullOrWhiteSpace($plain) -or $plain -match '[\x00-\x20\x7f]') {
            throw 'Enter a nonempty token without whitespace or control characters.'
        }
        $literal = '"' + $plain.Replace('\', '\\').Replace('"', '\"').Replace([string][char]0x2028, '\u2028').Replace([string][char]0x2029, '\u2029') + '"'
        $template = [IO.File]::ReadAllText($example)
        $content = $template.Replace("HOME_ASSISTANT_TOKEN = '';", ('HOME_ASSISTANT_TOKEN = ' + $literal + ';'))
        [IO.File]::WriteAllText($target, $content, [Text.UTF8Encoding]::new($false))
    } finally {
        if ($pointer -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
        $secret.Dispose()
        Remove-Variable plain, literal, content -ErrorAction SilentlyContinue
    }
    Write-Host 'Local configuration generated.'
} finally {
    Pop-Location
}
