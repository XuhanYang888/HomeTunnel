# HomeTunnel release procedure

For every version update, complete the following steps unless the user explicitly asks to defer or skip publication. Ordinary edits without a version update do not trigger a release.

1. Update the marketing version and increment the build number in `Resources/Info.plist`. Keep the README and download instructions current.
2. Run the Swift test suite and relevant UI or integration checks. Build and package with `Scripts/release.sh`. If a release build has already been tested locally, package that exact app using the archive and checksum steps in the script. Extract the ZIP and verify the app signature, architecture, version, build number and executable against the tested build.
3. Review the diff for private data and unrelated edits. Commit the version changes to `main`, create an annotated `v<version>` tag at that commit, and push the branch and tag together to `origin`. Never overwrite an existing tag or release.
4. Create a GitHub release draft in `XuhanYang888/HomeTunnel`. Cover changes since the last public release, installation requirements, signing status and checksum verification. Attach the macOS ZIP and its SHA-256 file. Verify the uploads and publish as the latest stable release.
5. Confirm the public release points to the intended commit. Download both assets without authentication and compare them with the local files. Report the commit, release and download links, test results and any remaining limitations.
