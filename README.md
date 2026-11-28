# IntuneAppFactory (IAF)

IntuneAppFactory is a set of PowerShell scripts used in a Jenkins Pipeline to detect, download, package and publish onboarded applications as a Win32 application to Intune, to ensure the latest version of onboarded applications are available in Intune.

# What it does

1. **Detect** – Checks every onboarded app (from IAF-App-Onboarding) against its source (Evergreen, Winget, GitHub, Storage Account) and finds newer versions not yet in Intune.
2. **Download & Package** – Downloads the new installers, wraps them with the PSADT template, code-signs and archives them.
3. **Publish** – Creates the Win32 app in Intune, assigns it to groups and sets supersedence and dependencies.
4. **Test** – Builds Login Enterprise smoke test VMs and runs the smoke test, WDAC, CrowdStrike and Qualys checks on the new version.
5. **Report & Notify** – Updates the App Catalogue and sends reports to app owners and the HCL team.

# Pipelines

| Pipeline | Function |
|---|---|
| `publish_e2e` (main) | End-to-end flow above. Runs twice daily or on demand for selected apps. |
| `PROD_LE_SMOKETEST_VM_CREATION` / `PROD_LE_TESTSUITE_CREATION` / `PROD_EXECUTE_LE_TESTSUITE` | Create LE test VMs and test suites, then run the smoke tests |
| `PROD_VM_SCANS` / `PROD_QUALYS_BASELINE_VALIDATION` | Security scans (WDAC, CrowdStrike, Qualys) on test VMs |
| `ContinuousTestResultPolling` | Collect test results and send the final summary e-mail |
| `PROD_IAT_VM_CREATION`, `AddDevicetoEntraGroup`, `FilterChange`, `PROD_APP_DELETION` | Supporting tasks: IAT VMs, group membership, assignment filters, app removal |