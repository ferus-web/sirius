#!/usr/bin/env bash

NIMFLAGS="--define:release --opt:speed --skipParentCfg:on --cc:clang --deepCopy:on"

fetchSubmodules() {
  echo ":: fetching submodules"
  git submodule update --init --recursive
}

installNeo() {
  echo ":: building neo"
  mkdir -p tools/bin

  cd tools/neo/
  nimble install --depsOnly || return
  nim c $NIMFLAGS --out:../bin/neo-real src/neo.nim || return

  cat > ../bin/neo <<'EOF'
#!/usr/bin/env bash
# Neo strips executable bits in its dependency cache before checking out tags.
export GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'core.fileMode=false'"
exec "$(dirname -- "$0")/neo-real" "$@"
EOF
  chmod +x ../bin/neo
}

fetchSubmodules || exit
installNeo
