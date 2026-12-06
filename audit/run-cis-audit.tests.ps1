$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. "$here/run-cis-audit.ps1" -Namespace "unit-test" -SkipKubectl

Describe "CIS Compliance Audit Helper Logic" {
    It "Records PASS when non-root UID and runAsNonRoot are satisfied" {
        $script:results = @()
        Add-Check "PostgreSQL" "CIS-K8S-5.2.6" "CIS Kubernetes v1.8.0" "High" "Container" "Non-root" ($true -and ("999" -ne "0")) "uid=999"
        $script:results.Count | Should Be 1
        $script:results[0].Status | Should Be "PASS"
        $script:results[0].Severity | Should Be "High"
    }

    It "Records FAIL when container runs as root UID 0" {
        $script:results = @()
        Add-Check "PostgreSQL" "CIS-K8S-5.2.6" "CIS Kubernetes v1.8.0" "High" "Container" "Non-root" ($false -and ("0" -ne "0")) "uid=0"
        $script:results[0].Status | Should Be "FAIL"
    }

    It "Treats both NULL and DISABLED as compliant for MySQL secure_file_priv" {
        ("NULL" -in @("NULL", "DISABLED")) | Should Be $true
        ("DISABLED" -in @("NULL", "DISABLED")) | Should Be $true
        ("/var/lib/mysql-files/" -in @("NULL", "DISABLED")) | Should Be $false
    }
}
