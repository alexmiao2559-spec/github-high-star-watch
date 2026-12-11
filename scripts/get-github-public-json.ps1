param(
 [Parameter(Mandatory)][string]$Uri,
 [string]$GhPath='gh'
)
$ErrorActionPreference='Stop'
$endpoint=[Uri]$Uri
if($endpoint.Scheme -ne 'https' -or $endpoint.Host -ne 'api.github.com' -or
   $endpoint.AbsolutePath -ne '/search/repositories' -or $endpoint.UserInfo) {
    throw 'Invalid GitHub repository search URL.'
}
for($attempt=1;$attempt -le 3;$attempt++) {
 $raw = & $GhPath api --hostname github.com --method GET $Uri 2>&1
 $exitCode=$LASTEXITCODE
 if($exitCode -eq 0) {
   $json=$raw -join "`n"
   if((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) {return ($json|ConvertFrom-Json -DateKind String)}
   return ($json|ConvertFrom-Json)
 }
 $message=$raw -join "`n"
 if($message -match 'HTTP (400|401|403|404|422|429)' -or $attempt -eq 3) {
    throw ('GitHub search failed. Check gh authentication and API rate limits. Exit code: '+$exitCode)
 }
 Start-Sleep -Seconds (5*$attempt)
}
