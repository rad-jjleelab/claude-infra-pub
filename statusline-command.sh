#!/bin/bash

# Read JSON input from stdin
input=$(cat)

# Extract core values
model_name=$(echo "$input" | jq -r '.model.display_name')
output_style=$(echo "$input" | jq -r '.output_style.name')
current_dir=$(echo "$input" | jq -r '.workspace.current_dir')

# Calculate context window percentage if usage data exists
usage=$(echo "$input" | jq '.context_window.current_usage')
context_info=""
if [ "$usage" != "null" ]; then
    current=$(echo "$usage" | jq '.input_tokens + .cache_creation_input_tokens + .cache_read_input_tokens')
    size=$(echo "$input" | jq '.context_window.context_window_size')
    pct=$((current * 100 / size))
    context_info=$(printf " | %d%% ctx" "$pct")
fi

# Git branch: query the cwd reported by the session, suppress all errors
# Use --no-optional-locks to avoid touching index.lock in a busy repo
git_info=""
if branch=$(git -C "$current_dir" --no-optional-locks symbolic-ref --short HEAD 2>/dev/null); then
    git_info=$(printf " | %s" "$branch")
fi

# Conda env: reflect the caller's $CONDA_DEFAULT_ENV when set
conda_info=""
if [ -n "$CONDA_DEFAULT_ENV" ]; then
    conda_info=$(printf " | conda:%s" "$CONDA_DEFAULT_ENV")
fi

# Build and print the status line
printf "%s | %s | %s%s%s%s" \
    "$model_name" "$output_style" "$current_dir" \
    "$context_info" "$git_info" "$conda_info"
