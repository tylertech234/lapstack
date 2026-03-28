#!/bin/sh
# Install popular extensions into code-server.
# Run inside the container: docker exec code-server /bin/sh /custom-cont-init.d/install-extensions.sh
# Or let LSIO's custom-cont-init.d auto-run it on container start.

set -e

EXTENSIONS="
  esbenp.prettier-vscode
  dbaeumer.vscode-eslint
  bradlc.vscode-tailwindcss
  eamodio.vscode-gitlens
  pkief.material-icon-theme
  formulahendry.auto-rename-tag
  formulahendry.auto-close-tag
  christian-kohler.path-intellisense
  ms-python.python
  ms-azuretools.vscode-docker
  redhat.vscode-yaml
  streetsidesoftware.code-spell-checker
  usernamehw.errorlens
"

for ext in $EXTENSIONS; do
  echo "Installing $ext..."
  /app/code-server/bin/code-server --install-extension "$ext" --force 2>/dev/null || true
done

echo "Extensions installed."
