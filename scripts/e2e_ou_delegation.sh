#!/usr/bin/env bash
# e2e_ou_delegation.sh — localnet end-to-end test of OU stake delegation.
#
# Publishes armature_staking, armature_framework and armature_proposals as they
# are on BASE (default origin/main) to a throwaway localnet, then upgrades
# armature_staking and armature_proposals to the working tree, leaving the
# framework at BASE: the release a real environment would get. Then, with
# real transactions (every governance step one PTB, as the hot potatoes
# require):
#
#   B   a staked OU (coin SUI) with delegate D1 holding 0.4 SUI of its own.
#   A   a Board OU with 1 SUI in its treasury:
#         joins B as a delegate with all of it, votes YES on B's proposal
#         against D1's NO, B executes the proposal, A unstakes, and A's
#         treasury holds exactly 1 SUI again.
#   A2  a staked OU with 1 SUI in its treasury: the same, each step through
#       A2's own staked vote.
#   Bound vote: A's delegate in B is bound to A (no cap object). A cannot vote
#       with A2's delegate; A hands its vote to A2 (AssignDelegateVoter), after
#       which A cannot vote with it either; A takes it back.
#   Old code: D1 unstakes through BASE's staking package (v1 bytecode) after
#       all of it, and B's total returns to zero.
#
# Everything runs in a temp dir with its own client config, so your ~/.sui
# config and the repo's packages are not touched.
#
# Usage: scripts/e2e_ou_delegation.sh [--keep]   (--keep leaves the localnet
# running and the temp dir in place). BASE=<git ref> picks the published base.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE="${BASE:-origin/main}"
KEEP=false
[[ "${1:-}" == "--keep" ]] && KEEP=true
WORK=$(mktemp -d)
CFG="$WORK/client.yaml"
RPC=http://127.0.0.1:9000
EPOCH_MS=20000
LOCALNET_PID=""

info() { echo -e "\033[1;34m[info]\033[0m $*"; }
pass() { echo -e "\033[1;32m[pass]\033[0m $*"; }
fail() { echo -e "\033[1;31m[FAIL]\033[0m $*" >&2; FAILED=1; }
die() { echo -e "\033[1;31m[FAIL]\033[0m $*" >&2; exit 1; }
FAILED=0

cleanup() {
  if ! $KEEP; then
    [[ -n "$LOCALNET_PID" ]] && kill "$LOCALNET_PID" 2>/dev/null || true
    rm -rf "$WORK"
  else
    info "kept: localnet pid $LOCALNET_PID, work dir $WORK"
  fi
}
trap cleanup EXIT

S() { sui client --client.config "$CFG" "$@"; }

# Evaluate a JS expression over JSON on stdin (`j` is the parsed value).
json() { node -e "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{const j=JSON.parse(d);const r=eval(process.argv[1]);console.log(r===undefined?'':String(r))})" "$1"; }

# The localnet fullnode serves gRPC only (no JSON-RPC since sui 1.86), and the
# CLI's dev-inspect prints no return values, so every read goes through
# `sui client object` and `sui client dynamic-field`. The epoch comes from a
# dev-inspect's effects.
current_epoch() {
  S ptb --move-call 0x2::tx_context::epoch --dev-inspect 2>/dev/null |
    sed -n 's/.*executed_epoch: \([0-9]*\).*/\1/p' | head -1
}

wait_next_epoch() { # wait until the epoch is past <epoch>
  local from=$1
  info "waiting for epoch $((from + 1)) (stake counts from the next epoch)"
  for _ in $(seq 1 120); do
    [[ $(current_epoch) -gt $from ]] && return 0
    sleep 1
  done
  die "epoch did not advance past $from"
}

# --- localnet + client ------------------------------------------------------

if curl -s -o /dev/null "$RPC"; then
  echo "Something is already listening on $RPC; stop it first." >&2
  exit 1
fi
info "starting localnet, ${EPOCH_MS} ms epochs (logs: $WORK/localnet.log)"
(cd "$WORK" && exec sui start --with-faucet --force-regenesis --epoch-duration-ms "$EPOCH_MS") \
  >"$WORK/localnet.log" 2>&1 </dev/null &
LOCALNET_PID=$!
disown "$LOCALNET_PID" # no "Terminated" notice when cleanup stops it
for _ in $(seq 1 90); do
  curl -s "$RPC/health" | grep -q up && break
  sleep 1
done

S -y envs >/dev/null 2>&1 || true
S new-env --alias localnet --rpc "$RPC" >/dev/null 2>&1 || true
S switch --env localnet >/dev/null
ADDR=$(S active-address)
for _ in $(seq 1 30); do
  S faucet >/dev/null 2>&1 && break
  sleep 1
done
sleep 3
# Newer CLIs print "Base58: ..." and "Hex: ..."; Move.toml wants the hex short id.
CHAIN=$(S chain-identifier | sed -n 's/^Hex: *//p')
[[ -n "$CHAIN" ]] || CHAIN=$(S chain-identifier)
info "localnet chain $CHAIN, sender $ADDR"

# --- workspace ----------------------------------------------------------------

PKGS="$WORK/packages"
mkdir -p "$PKGS"

add_env() { # add `localnet = "<chain>"` to a Move.toml
  python3 - "$1" "$CHAIN" <<'PY'
import sys
p, chain = sys.argv[1], sys.argv[2]
s = open(p).read()
s = s.replace('[environments]\n', f'[environments]\nlocalnet = "{chain}"\n', 1)
open(p, 'w').write(s)
PY
}

clean_pkg() { # drop build output and publish records, add the localnet env
  rm -rf "$1/build" "$1/Published.toml" "$1/Move.lock"
  add_env "$1/Move.toml"
}

git -C "$ROOT" archive "$BASE" packages/armature_staking packages/armature_framework \
  packages/armature_proposals | tar -x -C "$WORK"
for p in armature_staking armature_framework armature_proposals; do clean_pkg "$PKGS/$p"; done

PUB="$WORK/pub.toml"
# The framework alone costs about 2.3 SUI to publish on localnet.
PUBLISH_GAS=10000000000
LAST="$WORK/last.json"

# On failure the CLI may print the reason to stdout, so keep both in publish.err.
publish() {
  S test-publish "$1" --build-env localnet --pubfile-path "$PUB" --gas-budget "$PUBLISH_GAS" --json \
    >"$WORK/publish.out" 2>"$WORK/publish.err" || { cat "$WORK/publish.out" >>"$WORK/publish.err"; return 1; }
  cat "$WORK/publish.out"
}

upgrade() { # upgrade <dir> <cap>
  S test-upgrade "$1" --upgrade-capability "$2" --build-env localnet --pubfile-path "$PUB" \
    --gas-budget "$PUBLISH_GAS" --json >"$WORK/publish.out" 2>"$WORK/publish.err" ||
    { cat "$WORK/publish.out" >>"$WORK/publish.err"; return 1; }
  cat "$WORK/publish.out"
}

published_id() { json "j.objectChanges.find(c=>c.type==='published').packageId"; }
created_of() { # created_of <type substring> (on stdin JSON)
  json "(j.objectChanges.find(c=>c.type==='created'&&c.objectType.includes('$1'))||{}).objectId"
}

# --- publish BASE, then upgrade staking and proposals --------------------------

info "publishing armature_staking, armature_framework, armature_proposals at $BASE"
OUT=$(publish "$PKGS/armature_staking") || die "staking publish: $(tail -5 "$WORK/publish.err")"
STK1=$(echo "$OUT" | published_id)
STK_CAP=$(echo "$OUT" | created_of '::package::UpgradeCap')
REG=$(echo "$OUT" | created_of '::staking::StakingRegistry')
OUT=$(publish "$PKGS/armature_framework") || die "framework publish: $(tail -5 "$WORK/publish.err")"
FW=$(echo "$OUT" | published_id)
OUT=$(publish "$PKGS/armature_proposals") || die "proposals publish: $(tail -5 "$WORK/publish.err")"
P1=$(echo "$OUT" | published_id)
P_CAP=$(echo "$OUT" | created_of '::package::UpgradeCap')
info "staking v1 $STK1, framework $FW, proposals v1 $P1"

info "upgrading armature_staking to the working tree"
rm -rf "$PKGS/armature_staking" && cp -R "$ROOT/packages/armature_staking" "$PKGS/armature_staking"
clean_pkg "$PKGS/armature_staking"
if OUT=$(upgrade "$PKGS/armature_staking" "$STK_CAP"); then
  STK2=$(echo "$OUT" | published_id)
  pass "staking upgrade accepted as compatible: v2 $STK2"
else
  die "staking upgrade refused: $(tail -20 "$WORK/publish.err")"
fi

info "upgrading armature_proposals to the working tree (framework stays at $BASE)"
rm -rf "$PKGS/armature_proposals" && cp -R "$ROOT/packages/armature_proposals" "$PKGS/armature_proposals"
clean_pkg "$PKGS/armature_proposals"
if OUT=$(upgrade "$PKGS/armature_proposals" "$P_CAP"); then
  P2=$(echo "$OUT" | published_id)
  pass "proposals upgrade accepted, linked to framework v1 and staking v2: $P2"
else
  die "proposals upgrade refused: $(tail -20 "$WORK/publish.err")"
fi
LINKAGE=$(S object "$P2" --json 2>/dev/null | json "JSON.stringify(j.content.Package.linkage_table)")
if echo "$LINKAGE" | grep -q "$STK2" && echo "$LINKAGE" | grep -q "$FW"; then
  pass "proposals v2 linkage: framework $FW, staking $STK2"
else
  fail "proposals v2 linkage does not name framework v1 and staking v2: $LINKAGE"
fi

SUI="0x2::sui::SUI"
UM="$FW::update_metadata::UpdateMetadata"

# --- helpers over the chain ---------------------------------------------------------

ptb() { # ptb <label> <ptb args...>: run, keep the JSON in $LAST, abort on failure
  local label=$1
  shift
  if ! S ptb "$@" --gas-budget 2000000000 --json >"$LAST" 2>"$WORK/ptb.err"; then
    echo "--- $label failed:" >&2
    tail -30 "$WORK/ptb.err" >&2
    die "$label"
  fi
  local status
  status=$(json "j.effects.status.status" <"$LAST")
  [[ "$status" == "success" ]] || die "$label: $(json "JSON.stringify(j.effects.status)" <"$LAST")"
}

created() { created_of "$1" <"$LAST"; }
event() { # event <event type suffix> <field>
  json "(j.events.find(e=>e.type.endsWith('$1'))||{parsedJson:{}}).parsedJson.$2" <"$LAST"
}
event_where() { # event_where <type suffix> <key> <value> <field>: from the event whose <key> is <value>
  json "(j.events.find(e=>e.type.endsWith('$1')&&e.parsedJson.$2==='$3')||{parsedJson:{}}).parsedJson.$4" <"$LAST"
}
tx_epoch() { json "j.effects.executedEpoch" <"$LAST"; }

field() { # field <object id> <name>: first field of that name, at any depth
  S object "$1" --json 2>/dev/null | node -e "let d='';process.stdin.on('data',c=>d+=c).on('end',()=>{
    const find=o=>{if(o&&typeof o==='object'){if('$2' in o)return o['$2'];for(const v of Object.values(o)){const r=find(v);if(r!==undefined)return r}}};
    const r=find(JSON.parse(d));console.log(typeof r==='object'?JSON.stringify(r):String(r))})"
}

content() { S object "$1" --json 2>/dev/null | json "j.content.$2"; } # content <id> <field>

treasury_sui() { # the treasury's Balance<SUI> dynamic field, or 0 when it has none
  local f
  f=$(S dynamic-field "$1" --json 2>/dev/null | json "((j.dynamicFields||[]).find(d=>
    d.fieldObject.objectType.includes('::balance::Balance<0x0000000000000000000000000000000000000000000000000000000000000002::sui::SUI>'))||{}).fieldId")
  if [[ -z "$f" ]]; then echo 0; else content "$f" value; fi
}
delegate_power() { content "$1" power; } # staking::delegate_power reads this field
total_power() { content "$1" power; }    # staking::total_power reads this field

expect() { # expect <label> <actual> <expected>
  if [[ "$2" == "$3" ]]; then pass "$1 = $2"; else fail "$1 = $2 (expected $3)"; fi
}

exists() { S object "$1" --json >/dev/null 2>&1; }

binding() { # binding <delegate id> <field>: a field of a bound delegate's Binding
  local f
  f=$(S dynamic-field "$1" --json 2>/dev/null | json "((j.dynamicFields||[]).find(d=>
    d.fieldObject.objectType.includes('::staking::Binding'))||{}).fieldId")
  if [[ -z "$f" ]]; then echo none; else field "$f" "$2"; fi
}

ptb_refused() { # ptb_refused <label> <function> <abort code> <ptb args...>: must abort there
  local label=$1 fn=$2 code=$3 err status
  shift 3
  if S ptb "$@" --gas-budget 2000000000 --json >"$LAST" 2>"$WORK/ptb.err"; then
    status=$(json "j.effects.status.status" <"$LAST")
    if [[ "$status" == "success" ]]; then
      fail "$label: succeeded, expected an abort in $fn"
      return
    fi
    err=$(json "JSON.stringify(j.effects.status)" <"$LAST")
  else
    # The CLI reports a dry-run abort on stdout or stderr, depending on version.
    err=$(cat "$LAST" "$WORK/ptb.err")
  fi
  # "aborted within function '...::<fn>' ... with code <code>", or MoveAbort(... <fn> ..., <code>).
  if grep -q "::$fn" <<<"$err" && grep -Eq "with code $code([^0-9]|\$)|[^0-9]$code\) in command" <<<"$err"; then
    pass "$label refused: $fn aborted with $code"
  else
    printf '%s' "$err" >"$WORK/refused.err"
    fail "$label refused for another reason (full output in $WORK/refused.err): $(tail -c 600 <<<"$err")"
  fi
}

# --- B: staked OU, coin SUI, D1 with 0.4 SUI -----------------------------------------

D1_STAKE=400000000
FUNDS=1000000000

echo
info "== B: staked OU (coin SUI); CharterUpdate set to early pass and no delay for localnet"
ptb "create B" \
  --move-call "$FW::proposal::new_config" 1000u16 5000u16 0 3600000 0 0 --assign c0 \
  --move-call "$FW::proposal::with_early_pass" c0 true --assign cfg \
  --move-call "$FW::ou::new_type_init" "<$UM>" '"CharterUpdate"' cfg --assign init \
  --make-move-vec "<$FW::ou::ProposalTypeInit>" "[init]" --assign inits \
  --move-call "$FW::governance::init_staked" "<$SUI>" 1 1 1 "vector[@$ADDR]" --assign gov \
  --move-call "$FW::org::create_configured" gov '"B"' '"ipfs://b-original"' inits --assign b \
  --move-call "$STK2::staking::init_scope" "<$SUI>" "@$REG" b
B=$(created '::ou::OU')
TOTAL_B=$(created '::staking::TotalStake')
CHARTER_B=$(field "$B" charter_id)
FREEZE_B=$(field "$B" emergency_freeze_id)
info "B $B, TotalStake $TOTAL_B"

ptb "D1 registers in B" --move-call "$STK2::staking::register_delegate" "<$SUI>" "@$REG" "@$B"
D1=$(created '::staking::Delegate<')
D1_CAP=$(created '::staking::DelegateCap')
ptb "D1 stakes 0.4 SUI" \
  --split-coins gas "[$D1_STAKE]" --assign c \
  --move-call "$STK2::staking::stake" "<$SUI>" "@$D1" "@$TOTAL_B" c.0
D1_STAKE_OBJ=$(created '::staking::Stake<')
expect "B total stake" "$(total_power "$TOTAL_B")" "$D1_STAKE"

# --- A: Board OU ---------------------------------------------------------------------

echo
info "== A: Board OU, delegation types at their defaults, 1 SUI in its treasury"
ptb "create A" \
  --move-call "$FW::governance::init_board" "vector[@$ADDR]" --assign gov \
  --move-call "$P2::delegation_setup::board_type_inits" "<$SUI>" '"SUI"' --assign inits \
  --move-call "$FW::org::create_configured" gov '"A"' '""' inits
A=$(created '::ou::OU')
TREASURY_A=$(field "$A" treasury_id)
VAULT_A=$(field "$A" capability_vault_id)
FREEZE_A=$(field "$A" emergency_freeze_id)
ptb "fund A" --split-coins gas "[$FUNDS]" --assign c \
  --move-call "$FW::treasury_vault::deposit" "<$SUI>" "@$TREASURY_A" c.0
A_BEFORE=$(treasury_sui "$TREASURY_A")
expect "A treasury before" "$A_BEFORE" "$FUNDS"

info "A: JoinAsDelegate (submit, vote, execute and handler in one PTB)"
ptb "A joins B" \
  --move-call "$P2::join_as_delegate::new" "<$SUI>" "@$B" "$FUNDS" --assign p \
  --move-call "$FW::board_voting::submit_vote_execute" "<$P2::join_as_delegate::JoinAsDelegate<$SUI>>" \
  "@$A" none p "@$FREEZE_A" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_join_as_delegate" "<$SUI>" \
  "@$A" "@$TREASURY_A" "@$VAULT_A" "@$REG" "@$TOTAL_B" t
A_DELEGATE=$(event '::delegation_ops::JoinedAsDelegate' delegate_id)
A_HELD_STAKE=$(event '::delegation_ops::JoinedAsDelegate' stake_id)
JOIN_EPOCH=$(tx_epoch)
expect "A treasury after join" "$(treasury_sui "$TREASURY_A")" 0
expect "A's delegate weight in B" "$(delegate_power "$A_DELEGATE")" "$FUNDS"
expect "B total stake" "$(total_power "$TOTAL_B")" "$((D1_STAKE + FUNDS))"
expect "A's delegate is bound to A (principal)" "$(binding "$A_DELEGATE" principal)" "$A"
expect "A's delegate votes for A (voter)" "$(binding "$A_DELEGATE" voter)" "$A"
if binding "$A_DELEGATE" issuer | grep -q '::delegation_ops::DelegationAuth'; then
  pass "A's delegate issuer = delegation_ops::DelegationAuth"
else
  fail "A's delegate issuer = $(binding "$A_DELEGATE" issuer)"
fi
expect "held stake owner (object, not an account)" "$(field "$A_HELD_STAKE" owner | json "Object.keys(j)[0]")" ObjectOwner

wait_next_epoch "$JOIN_EPOCH"

info "B: D1 proposes a CharterUpdate and votes NO"
ptb "D1 submits on B" \
  --move-call "$FW::update_metadata::new" '"ipfs://b-set-by-board-ou-vote"' --assign up \
  --move-call "$FW::staked_voting::submit_proposal" "<$UM,$SUI>" \
  "@$B" "@$D1" "@$D1_CAP" "@$TOTAL_B" none up @0x6
PROP=$(created '::proposal::Proposal<')
ptb "D1 votes NO" --move-call "$FW::staked_voting::vote" "<$UM,$SUI>" \
  "@$PROP" "@$B" "@$D1" "@$D1_CAP" false @0x6
expect "B proposal NO weight" "$(field "$PROP" no_weight)" "$D1_STAKE"
expect "B proposal YES weight" "$(field "$PROP" yes_weight)" 0

info "A: CastDelegateVote YES (one PTB)"
ptb "A votes in B" \
  --move-call "$P2::cast_delegate_vote::new" "@$A_DELEGATE" "@$B" "@$PROP" true --assign p \
  --move-call "$FW::board_voting::submit_vote_execute" "<$P2::cast_delegate_vote::CastDelegateVote>" \
  "@$A" none p "@$FREEZE_A" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_cast_delegate_vote" "<$UM,$SUI>" \
  "@$A" "@$B" "@$PROP" "@$A_DELEGATE" t @0x6
# The PTB also carries A's own Board proposal, so match B's events by id.
expect "weight of A's vote on B's proposal" \
  "$(event_where '::proposal::StakedVoteCast' delegate_id "$A_DELEGATE" weight)" "$FUNDS"
expect "B proposal passed by A's vote, YES weight" \
  "$(event_where '::proposal::ProposalPassed' proposal_id "$PROP" yes_weight)" "$FUNDS"
expect "B proposal YES weight" "$(field "$PROP" yes_weight)" "$FUNDS"

info "B: the executor executes the CharterUpdate the vote carried"
ptb "B executes" \
  --move-call "$FW::staked_voting::ticket_from_vote_by_executor" "<$UM>" \
  "@$B" "@$PROP" "@$FREEZE_B" @0x6 --assign t \
  --move-call "$FW::admin_ops::execute_update_metadata" "@$CHARTER_B" t
expect "B charter metadata" "$(field "$CHARTER_B" metadata_uri)" "ipfs://b-set-by-board-ou-vote"

info "A: UnstakeToTreasury (one PTB)"
ptb "A unstakes" \
  --move-call "$P2::unstake_to_treasury::new" "<$SUI>" "@$A_HELD_STAKE" --assign p \
  --move-call "$FW::board_voting::submit_vote_execute" "<$P2::unstake_to_treasury::UnstakeToTreasury<$SUI>>" \
  "@$A" none p "@$FREEZE_A" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_unstake_to_treasury" "<$SUI>" \
  "@$TREASURY_A" "@$VAULT_A" "@$REG" "@$A_DELEGATE" "@$TOTAL_B" t
expect "unstaked amount" "$(event '::delegation_ops::StakeReturnedToTreasury' amount)" "$FUNDS"
expect "A treasury after unstake (same as before)" "$(treasury_sui "$TREASURY_A")" "$A_BEFORE"
expect "A's delegate weight in B" "$(delegate_power "$A_DELEGATE")" 0
expect "B total stake" "$(total_power "$TOTAL_B")" "$D1_STAKE"
if exists "$A_HELD_STAKE"; then fail "A's held stake still exists"; else pass "A's held stake deleted"; fi

# --- A2: staked OU -------------------------------------------------------------------

echo
info "== A2: staked OU (coin SUI), 1 SUI in its treasury, its own holder staking 0.5 SUI"
# CastDelegateVote at its default (early pass, no delay). JoinAsDelegate and
# UnstakeToTreasury default to a 7-day vote and a 1-day delay; on localnet
# they get early pass and no delay instead, same bits.
A2_OWN=500000000
ptb "create A2" \
  --move-call "$FW::proposal::new_config" 1000u16 8000u16 0 3600000 0 0 --assign c0 \
  --move-call "$FW::proposal::with_early_pass" c0 true --assign fast \
  --move-call "$P2::type_permissions::stake_from_treasury" --assign join_bits \
  --move-call "$FW::proposal::with_permissions" fast join_bits --assign join_cfg \
  --move-call "$P2::type_permissions::unstake_to_treasury" --assign unstake_bits \
  --move-call "$FW::proposal::with_permissions" fast unstake_bits --assign unstake_cfg \
  --move-call "$FW::ou::new_type_init" "<$P2::join_as_delegate::JoinAsDelegate<$SUI>>" \
  '"JoinAsDelegate<SUI>"' join_cfg --assign i1 \
  --move-call "$FW::ou::new_type_init" "<$P2::unstake_to_treasury::UnstakeToTreasury<$SUI>>" \
  '"UnstakeToTreasury<SUI>"' unstake_cfg --assign i2 \
  --move-call "$P2::delegation_setup::staked_vote_type_init" --assign i3 \
  --make-move-vec "<$FW::ou::ProposalTypeInit>" "[i1, i2, i3]" --assign inits \
  --move-call "$FW::governance::init_staked" "<$SUI>" 1 1 1 "vector[]" --assign gov \
  --move-call "$FW::org::create_configured" gov '"A2"' '""' inits --assign a2 \
  --move-call "$STK2::staking::init_scope" "<$SUI>" "@$REG" a2
A2=$(created '::ou::OU')
TOTAL_A2=$(created '::staking::TotalStake')
TREASURY_A2=$(field "$A2" treasury_id)
VAULT_A2=$(field "$A2" capability_vault_id)
FREEZE_A2=$(field "$A2" emergency_freeze_id)
ptb "A2's delegate registers" --move-call "$STK2::staking::register_delegate" "<$SUI>" "@$REG" "@$A2"
AD=$(created '::staking::Delegate<')
AD_CAP=$(created '::staking::DelegateCap')
ptb "A2's holder stakes" --split-coins gas "[$A2_OWN]" --assign c \
  --move-call "$STK2::staking::stake" "<$SUI>" "@$AD" "@$TOTAL_A2" c.0
ptb "fund A2" --split-coins gas "[$FUNDS]" --assign c \
  --move-call "$FW::treasury_vault::deposit" "<$SUI>" "@$TREASURY_A2" c.0
A2_BEFORE=$(treasury_sui "$TREASURY_A2")
wait_next_epoch "$(tx_epoch)"

a2_submit() { # a2_submit <label> <payload type> <payload move-call args...>
  local label=$1 ptype=$2
  shift 2
  ptb "$label: A2 submits" "$@" --assign p \
    --move-call "$FW::staked_voting::submit_proposal" "<$ptype,$SUI>" \
    "@$A2" "@$AD" "@$AD_CAP" "@$TOTAL_A2" none p @0x6
  A2_PROP=$(created '::proposal::Proposal<')
}

info "A2: JoinAsDelegate through A2's staked vote"
a2_submit "join" "$P2::join_as_delegate::JoinAsDelegate<$SUI>" \
  --move-call "$P2::join_as_delegate::new" "<$SUI>" "@$B" "$FUNDS"
ptb "A2 votes, executes JoinAsDelegate" \
  --move-call "$FW::staked_voting::vote" "<$P2::join_as_delegate::JoinAsDelegate<$SUI>,$SUI>" \
  "@$A2_PROP" "@$A2" "@$AD" "@$AD_CAP" true @0x6 \
  --move-call "$FW::staked_voting::ticket_from_vote" "<$P2::join_as_delegate::JoinAsDelegate<$SUI>,$SUI>" \
  "@$A2" "@$A2_PROP" "@$AD" "@$AD_CAP" "@$FREEZE_A2" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_join_as_delegate" "<$SUI>" \
  "@$A2" "@$TREASURY_A2" "@$VAULT_A2" "@$REG" "@$TOTAL_B" t
A2_DELEGATE=$(event '::delegation_ops::JoinedAsDelegate' delegate_id)
A2_HELD_STAKE=$(event '::delegation_ops::JoinedAsDelegate' stake_id)
expect "A2 treasury after join" "$(treasury_sui "$TREASURY_A2")" 0
expect "A2's delegate weight in B" "$(delegate_power "$A2_DELEGATE")" "$FUNDS"
wait_next_epoch "$(tx_epoch)"

info "B: D1 proposes a second CharterUpdate and votes NO"
ptb "D1 submits on B" \
  --move-call "$FW::update_metadata::new" '"ipfs://b-set-by-staked-ou-vote"' --assign up \
  --move-call "$FW::staked_voting::submit_proposal" "<$UM,$SUI>" \
  "@$B" "@$D1" "@$D1_CAP" "@$TOTAL_B" none up @0x6
PROP2=$(created '::proposal::Proposal<')
ptb "D1 votes NO" --move-call "$FW::staked_voting::vote" "<$UM,$SUI>" \
  "@$PROP2" "@$B" "@$D1" "@$D1_CAP" false @0x6

# ENotVoter in armature_staking::staking.
E_NOT_VOTER=9

info "Bound vote: A's board cannot vote with A2's delegate"
ptb_refused "A votes with A2's delegate" lend_delegate_cap "$E_NOT_VOTER" \
  --move-call "$P2::cast_delegate_vote::new" "@$A2_DELEGATE" "@$B" "@$PROP2" true --assign p \
  --move-call "$FW::board_voting::submit_vote_execute" "<$P2::cast_delegate_vote::CastDelegateVote>" \
  "@$A" none p "@$FREEZE_A" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_cast_delegate_vote" "<$UM,$SUI>" \
  "@$A" "@$B" "@$PROP2" "@$A2_DELEGATE" t @0x6

info "Bound vote: A hands its vote in B to A2, then cannot vote with it, then takes it back"
assign_a() { # assign_a <voter OU>: A's board runs AssignDelegateVoter for A's delegate
  ptb "A assigns its vote to $1" \
    --move-call "$P2::assign_delegate_voter::new" "@$A_DELEGATE" "@$1" --assign p \
    --move-call "$FW::board_voting::submit_vote_execute" "<$P2::assign_delegate_voter::AssignDelegateVoter>" \
    "@$A" none p "@$FREEZE_A" @0x6 --assign t \
    --move-call "$P2::delegation_ops::execute_assign_delegate_voter" "<$SUI>" "@$1" "@$A_DELEGATE" "@$TOTAL_B" t
}
assign_a "$A2"
expect "A's delegate voter after assigning" "$(binding "$A_DELEGATE" voter)" "$A2"
expect "A's delegate principal after assigning" "$(binding "$A_DELEGATE" principal)" "$A"
ptb_refused "A votes with its assigned delegate" lend_delegate_cap "$E_NOT_VOTER" \
  --move-call "$P2::cast_delegate_vote::new" "@$A_DELEGATE" "@$B" "@$PROP2" true --assign p \
  --move-call "$FW::board_voting::submit_vote_execute" "<$P2::cast_delegate_vote::CastDelegateVote>" \
  "@$A" none p "@$FREEZE_A" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_cast_delegate_vote" "<$UM,$SUI>" \
  "@$A" "@$B" "@$PROP2" "@$A_DELEGATE" t @0x6
assign_a "$A"
expect "A's delegate voter after taking it back" "$(binding "$A_DELEGATE" voter)" "$A"

info "A2: CastDelegateVote YES through A2's staked vote (default config: early pass)"
a2_submit "cast" "$P2::cast_delegate_vote::CastDelegateVote" \
  --move-call "$P2::cast_delegate_vote::new" "@$A2_DELEGATE" "@$B" "@$PROP2" true
ptb "A2 votes, executes CastDelegateVote" \
  --move-call "$FW::staked_voting::vote" "<$P2::cast_delegate_vote::CastDelegateVote,$SUI>" \
  "@$A2_PROP" "@$A2" "@$AD" "@$AD_CAP" true @0x6 \
  --move-call "$FW::staked_voting::ticket_from_vote" "<$P2::cast_delegate_vote::CastDelegateVote,$SUI>" \
  "@$A2" "@$A2_PROP" "@$AD" "@$AD_CAP" "@$FREEZE_A2" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_cast_delegate_vote" "<$UM,$SUI>" \
  "@$A2" "@$B" "@$PROP2" "@$A2_DELEGATE" t @0x6
# The PTB also carries A2's own vote on its CastDelegateVote proposal (the
# holder's 0.5 SUI), so match B's events by id.
expect "weight of A2's vote on B's proposal" \
  "$(event_where '::proposal::StakedVoteCast' delegate_id "$A2_DELEGATE" weight)" "$FUNDS"
expect "A2 holder's vote on A2's own proposal" \
  "$(event_where '::proposal::StakedVoteCast' delegate_id "$AD" weight)" "$A2_OWN"
expect "B proposal passed by A2's vote, YES weight" \
  "$(event_where '::proposal::ProposalPassed' proposal_id "$PROP2" yes_weight)" "$FUNDS"

ptb "B executes" \
  --move-call "$FW::staked_voting::ticket_from_vote_by_executor" "<$UM>" \
  "@$B" "@$PROP2" "@$FREEZE_B" @0x6 --assign t \
  --move-call "$FW::admin_ops::execute_update_metadata" "@$CHARTER_B" t
expect "B charter metadata" "$(field "$CHARTER_B" metadata_uri)" "ipfs://b-set-by-staked-ou-vote"

info "A2: UnstakeToTreasury through A2's staked vote"
a2_submit "unstake" "$P2::unstake_to_treasury::UnstakeToTreasury<$SUI>" \
  --move-call "$P2::unstake_to_treasury::new" "<$SUI>" "@$A2_HELD_STAKE"
ptb "A2 votes, executes UnstakeToTreasury" \
  --move-call "$FW::staked_voting::vote" "<$P2::unstake_to_treasury::UnstakeToTreasury<$SUI>,$SUI>" \
  "@$A2_PROP" "@$A2" "@$AD" "@$AD_CAP" true @0x6 \
  --move-call "$FW::staked_voting::ticket_from_vote" "<$P2::unstake_to_treasury::UnstakeToTreasury<$SUI>,$SUI>" \
  "@$A2" "@$A2_PROP" "@$AD" "@$AD_CAP" "@$FREEZE_A2" @0x6 --assign t \
  --move-call "$P2::delegation_ops::execute_unstake_to_treasury" "<$SUI>" \
  "@$TREASURY_A2" "@$VAULT_A2" "@$REG" "@$A2_DELEGATE" "@$TOTAL_B" t
expect "A2 treasury after unstake (same as before)" "$(treasury_sui "$TREASURY_A2")" "$A2_BEFORE"
expect "A2's delegate weight in B" "$(delegate_power "$A2_DELEGATE")" 0
expect "B total stake" "$(total_power "$TOTAL_B")" "$D1_STAKE"
expect "A2's own stake untouched" "$(delegate_power "$AD")" "$A2_OWN"

# --- the original exit path ------------------------------------------------------------

echo
info "== D1 unstakes through staking v1 ($STK1), the code holders already trust"
ptb "D1 unstakes via v1" \
  --move-call "$STK1::staking::unstake" "<$SUI>" "@$D1_STAKE_OBJ" "@$D1" "@$TOTAL_B" --assign coin \
  --transfer-objects "[coin]" "@$ADDR"
expect "D1 got back" "$(event '::staking::Unstaked' amount)" "$D1_STAKE"
expect "B total stake" "$(total_power "$TOTAL_B")" 0

echo
if [[ $FAILED -eq 0 ]]; then
  pass "OU delegation end-to-end passed"
else
  fail "OU delegation end-to-end FAILED"
fi
exit $FAILED
