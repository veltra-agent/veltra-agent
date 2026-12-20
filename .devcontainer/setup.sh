#!/usr/bin/env bash
# Installs Foundry and builds the contracts.
set -euo pipefail

curl -fsSL https://foundry.paradigm.xyz | bash
export PATH="$HOME/.foundry/bin:$PATH"
foundryup --install v1.10.1

cd contracts
forge install foundry-rs/forge-std@v1.17.0 --no-git
forge build
echo "Ready. Run 'npm test' here, and 'forge test' in contracts/."
