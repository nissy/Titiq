# Finds the Python that the dictionary scripts run. Dot-source this file.
# macOS usually has no `python` command and its python3 can be older than
# 3.12, so try python3.12, python3 and python in turn and take the first
# one that is 3.12 or later. On Windows, a python3 that is only the
# Microsoft Store launcher fails the version check and is skipped.
function Resolve-MozcotPython {
    foreach ($Name in @("python3.12", "python3", "python")) {
        foreach ($Command in @(Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue)) {
            try {
                & $Command.Source -c "import sys; sys.exit(0 if sys.version_info >= (3, 12) else 1)" 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    return $Command.Source
                }
            } catch {
                continue
            }
        }
    }
    throw "Python 3.12 or later was not found (tried python3.12, python3, python on PATH)."
}
