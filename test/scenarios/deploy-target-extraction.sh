# deploy-target-extraction — SPEC v3 (A) "Deploy allowlist + target
# extraction": each documented command pattern yields the documented action +
# normalized (trim, lowercase) target. Covers every allowlist row plus the two
# structural rules the SPEC calls out: normalization and &&/; chain scanning.
#
#   git push origin dev                    -> push     / dev
#   git push origin main                   -> push     / main
#   gh pr merge 7 --base main              -> pr-merge / main
#   terraform apply -var-file=prod.tfvars  -> apply    / prod   (var-file says prod)
#   tofu apply -chdir=infra/prod           -> apply    / prod   (dir says prod; tofu alias)
#   git merge hotfix                       -> merge    / dev    (current branch merged INTO)
#   git push origin PROD-Fix               -> push     / prod-fix (lowercased/normalized)
#   npm ci && git push origin release-chain-> push     / release-chain (chain segment scan)
#
# A conservative non-match (git status) is asserted to add no deploy record.
. "$HARNESS_DIR/lib/v3.sh"

# expect_deploy <command> <action> <target> — run the pre-hook and assert a
# matching deploy start record landed. Uses a per-call time bump so records stay
# distinct and ordering is never a factor.
expect_deploy() {
  advance_ms 1000
  hook_bash_pre "$A" "$REPO" "$1"
  expect_ok "hook-bash-pre: $1"
  assert_feed_ge ".kind==\"deploy\" and .phase==\"start\" and .action==\"$2\" and .target==\"$3\" and .session_id==\"$A\"" 1 \
    "[$1] -> action=$2 target=$3"
}

scenario_run() {
  standard_repo
  # Deterministic current branch for the merge (target = branch merged INTO).
  git -C "$REPO" checkout -q -b dev
  A=$(spawn_session alice "$REPO")
  hook_join "$A" "$REPO"; expect_ok "hook-join alice"

  expect_deploy "git push origin dev"                     push     dev
  expect_deploy "git push origin main"                    push     main
  expect_deploy "gh pr merge 7 --base main"               pr-merge main
  expect_deploy "terraform apply -var-file=prod.tfvars"   apply    prod
  expect_deploy "tofu apply -chdir=infra/prod"            apply    prod
  expect_deploy "git merge hotfix"                        merge    dev
  expect_deploy "git push origin PROD-Fix"                push     prod-fix
  expect_deploy "npm ci && git push origin release-chain" push     release-chain

  # `gh workflow run` dispatches CI that routinely applies terraform to a real
  # environment. It produced NO record, so two sessions dispatching applies at
  # once had to warn each other by hand. Target is --ref: the environment being
  # changed, which is what concurrent-deploy detection compares.
  expect_deploy "gh workflow run terraform.yml --ref dev"      workflow-run:terraform.yml dev
  expect_deploy "gh workflow run deploy.yml -r main"           workflow-run:deploy.yml    main
  expect_deploy "gh workflow run terraform.yml --ref=PROD"     workflow-run:terraform.yml prod

  # -- conservative non-match: a plain git subcommand records nothing -------
  before=$(feed_count '.kind=="deploy"')
  advance_ms 1000
  hook_bash_pre "$A" "$REPO" "git status"
  expect_ok "hook-bash-pre git status"
  after=$(feed_count '.kind=="deploy"')
  assert_eq "$after" "$before" "a non-deploy git subcommand must record no deploy"
}
