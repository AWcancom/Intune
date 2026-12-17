$uninstallPaths = @(
  'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
  'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)

$items = foreach ($path in $uninstallPaths) {
  try {
    Get-ChildItem $path -ErrorAction Stop | ForEach-Object {
      Get-ItemProperty $_.PsPath -ErrorAction SilentlyContinue
    }
  } catch { }
}

# Is Runtime installed?
$runtime = $items | Where-Object {
  $_.DisplayName -and ($_.DisplayName -match 'Access Runtime')
}

# Is any full Access installed? (Standalone Access or M365 Apps incl. Access)
$fullAccessCandidates = $items | Where-Object {
  $_.DisplayName -and (
      $_.DisplayName -match 'Microsoft Access(?!.*Runtime)' -or
      $_.DisplayName -match 'Microsoft 365 Apps' -or
      $_.DisplayName -match 'Office 365' -or
      $_.DisplayName -match 'Microsoft Office'
  )
}

if ($runtime) {
  # Runtime present -> treat as not-full
  exit 0
} elseif ($fullAccessCandidates) {
  # Full Access (or suite including Access) is present and Runtime is not
   Write-Output "Installed"
} else {
  # Neither found
  exit 0
}