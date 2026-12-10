# shellcheck shell=bash
# User configuration for shell helpers.
# Location: ${XDG_CONFIG_HOME:-$HOME/.config}/helpers/config.sh
#
# Run `helpers config` to edit this file, then `helpers reload` to apply changes.
# You can also place personal/company-specific modules in:
#   ${XDG_CONFIG_HOME:-$HOME/.config}/helpers/modules/*.sh

# --- Projects & Git navigation ------------------------------------------------
# Base directory for `clone`, `prj`, `prjcode`, and `git_clean_worktrees --all`
# export HELPERS_SRC_DIR="$HOME/Src"

# Max directory depth when scanning HELPERS_SRC_DIR for Git repositories (0 = unlimited)
# export HELPERS_SRC_DEPTH=6

# Optional legacy/archive projects directory for `prjold` / `prjcodeold`
# export HELPERS_SRC_OLD_DIR="$HOME/SrcOld"

# Directory for `work` / `workcode`
# export HELPERS_WORK_DIR="$HOME/Work"
# export HELPERS_WORK_DEPTH=2

# Editor command used by `prjcode` / `workcode` / `helpers config`
# export HELPERS_EDITOR="code"

# Colon-separated protected branches never offered for deletion by `git_clean_branches`
# export HELPERS_GIT_PROTECTED_BRANCHES="main:master:develop"

# --- AWS ----------------------------------------------------------------------
# Colon-separated PostgreSQL IAM usernames shown in `awspsql` fzf picker
# Example: export HELPERS_AWSPSQL_USERS="iam_jane.doe:iam_ro_jane.doe"
# export HELPERS_AWSPSQL_USERS=""

# Fallback AWS region when the selected AWS profile has no configured region
# export HELPERS_AWS_DEFAULT_REGION="eu-west-1"

# --- GitLab -------------------------------------------------------------------
# Default token acquisition mode for `gl_token`: auto | pat | oauth
# export HELPERS_GITLAB_DEFAULT_MODE="auto"

# Default target env var preset for `gl_token`: gitlab | tf-state | tf-provider | tf-all | tf-var
# export HELPERS_GITLAB_DEFAULT_FOR="gitlab"
