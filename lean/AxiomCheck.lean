import Rc

/-!
Axiom audit entry point for the Lean-native RC runtime.

Run via `lean/scripts/check-axioms.sh` (which also rejects placeholder
proofs in `lean/Rc` and this file) or directly:

  `cd lean && lake env lean AxiomCheck.lean`

Expected dependencies for every theorem printed here:
- the standard Lean axioms only (`propext`, `Quot.sound`,
  `Classical.choice`), plus
- allowlisted `Rc.FFI` axioms (see `Rc/FFI.lean`) when a theorem
  actually uses an FFI primitive. Anything else is a new axiom or a
  placeholder proof and must be investigated before merging.
-/

namespace AxiomCheck

/-- Effects-free example: pure `Nat` arithmetic, proved from Lean core
alone. This is the control case — it must depend on no `Rc.FFI` axiom. -/
theorem add_comm_example (n m : Nat) : n + m = m + n :=
  Nat.add_comm n m

/-- FFI-using example: this wrapper is proved from the `Rc.FFI.sha256_len`
axiom alone, so its dependency list must name that axiom. -/
theorem sha256_size_example (b : ByteArray) : (Rc.FFI.sha256 b).size = 32 :=
  Rc.FFI.sha256_len b

/-- Effects-types-only example: uses `Rc.Signal` from `Rc.Effects` but no
FFI primitive, so it must depend on no `Rc.FFI` axiom. -/
theorem signal_int_ne_kill : Rc.Signal.int ≠ Rc.Signal.kill := by
  decide

end AxiomCheck

-- The axiom under audit itself: `sha256_len` is an axiom in `Rc.FFI`,
-- so it must list itself as a dependency (its statement also names
-- `Rc.FFI.sha256`, so that axiom is listed too).
#print axioms Rc.FFI.sha256_len

-- Chain check: a proved theorem wrapping the axiom above.
#print axioms AxiomCheck.sha256_size_example

-- Control case: pure theorem, standard Lean axioms only.
#print axioms AxiomCheck.add_comm_example

-- Effects types are plain inductives: no FFI axiom either.
#print axioms AxiomCheck.signal_int_ne_kill

-- Unified swarm modules (2026-12-28): key theorem per module.
-- Expected: standard axioms only, plus the `Rc.FFI` axioms named.
#print axioms Rc.DiagnosticsTypes.no_plaintext_in_diagnostics
#print axioms Rc.ProtocolFrames.encode_decode_roundtrip
#print axioms Rc.ProtocolFrames.decoder_pending_bound
#print axioms Rc.CapabilityNegotiation.negotiated_subset_both_sides
#print axioms Rc.CapabilityNegotiation.advertisement_not_authority
#print axioms Rc.Scheduler.nextOccurrence_strict
#print axioms Rc.Scheduler.tick_at_most_once
#print axioms Rc.LockAuthority.lock_tofu_once
#print axioms Rc.LockAuthority.generation_monotone
#print axioms Rc.LockAuthority.owner_never_lost
#print axioms Rc.GrantValidity.expired_grant_never_accepted
#print axioms Rc.GrantValidity.terminal_requires_terminal_scope
#print axioms Rc.GrantValidity.observe_accepts_terminal_grant
#print axioms Rc.AuthAcceptance.burn_on_fail
#print axioms Rc.AuthAcceptance.ceremony_yields_at_most_one_session
#print axioms Rc.OriginPolicy.parseOrigin_valid_sound
#print axioms Rc.ExecutionLease.single_writer
#print axioms Rc.ExecutionLease.expiry_fires_once
#print axioms Rc.Journal.append_next_monotone
#print axioms Rc.Journal.read_nextCursor_correct
#print axioms Rc.Journal.bounded_after_append
#print axioms Rc.ReplayRegistry.no_replay_after_persist
#print axioms Rc.ReplayRegistry.claim_before_spawn
#print axioms Rc.ReplayRegistry.sync_absent_becomes_lost
#print axioms Rc.ControlSession.nonce_unique
#print axioms Rc.ControlSession.closed_terminal
#print axioms Rc.ControlSession.key_agreement
#print axioms Rc.UpdateAdmission.no_downgrade
#print axioms Rc.UpdateAdmission.same_digest_noop
#print axioms Rc.ShellParser.parser_total
#print axioms Rc.ShellParser.rcshell_never_system_shell
#print axioms Rc.EnvPolicy.unset_removes
#print axioms Rc.EnvPolicy.pathConflict_sound
#print axioms Rc.CryptoVerify.generator_on_curve
#print axioms Rc.CryptoVerify.verifyCose_sound_point
#print axioms Rc.CryptoVerify.verifyEd_sound_sizes
#print axioms Rc.CborDecode.decode_consumes_le
#print axioms Rc.CborDecode.rejects_indefinite
#print axioms Rc.StorageCas.commit_increments_rev
#print axioms Rc.StorageCas.commit_conflict_unchanged
#print axioms Rc.Step.invariant_preserved
#print axioms Rc.Step.runEvents_effects_order

-- Phase 2: composition, codecs, transport, lifecycle.
#print axioms Rc.Composition.spawn_implies_gate
#print axioms Rc.WireCodec.encTuple_inj
#print axioms Rc.McpCursor.coalesce_preserves_bytes
#print axioms Rc.HttpAuthz.unknown_route_denied
#print axioms Rc.ShellExecutor.pipeline_one_group
#print axioms Rc.ServiceUnit.execStart_no_unquoted_percent
#print axioms Rc.Ed25519Verify.rfc8032_test1
#print axioms Rc.TransportBounds.oversize_closes
#print axioms Rc.NodeLifecycle.erase_only_on_410_or_uninstall
#print axioms Rc.InstallerAdmission.admit_requires_exact_url

-- Phase 3: server/domain state machines + runtime glue + burndowns.
#print axioms Rc.WorkspaceMembership.last_owner_preserved
#print axioms Rc.DeviceRegistry.revoked_stays_revoked
#print axioms Rc.ServerSessions.rotation_kills_presented
#print axioms Rc.OAuthLifecycle.refresh_requires_live_grant
#print axioms Rc.Config.prod_never_dev
#print axioms Rc.ProcessPolicy.no_spawn_without_canExecute
#print axioms Rc.CronParser.parse_total
#print axioms Rc.TimerHeap.nextWakeup_is_min
#print axioms Rc.Activation.recover_never_activates_mismatched
#print axioms Rc.PermissionPolicy.winValid_single_ace
#print axioms Rc.CliParser.unknown_command_rejected
#print axioms Rc.QrPairing.claim_single_use_state
#print axioms Rc.Enrollment.token_single_use
#print axioms Rc.HttpParse.route_device_id_capture
#print axioms Rc.Runtime.model_spawn_after_failed_persist_aborts
#print axioms Rc.Runtime.driveModel_eq_runEvents
#print axioms Rc.JournalContent.read_content_eq_slice
#print axioms Rc.JournalContent.append_preserves_invSat
#print axioms Rc.CalendarProof.civil_roundtrip
#print axioms Rc.LockCodec.snapshotCanonical_inj
#print axioms Rc.ShellLexerComplete.tokenize_complete
#print axioms Rc.ShellChecked.parseChecked_ok_balanced

-- Phase 4: unrepresentable-state subtypes, policies, boundary parsers.
#print axioms Rc.ValidatedCore.hexDigestOfSha256_val
#print axioms Rc.ValidatedLock.verifiedTransition_gen_succ
#print axioms Rc.VerifiedGrant.verifiedMcp_gateOk
#print axioms Rc.VerifiedGrant.gateOk_trySpawn_ok
#print axioms Rc.SafePath.safeJoin_no_dotdot
#print axioms Rc.RateLimit.refill_never_exceeds_cap
#print axioms Rc.RetryPolicy.delay_le_cap
#print axioms Rc.Quota.available_correct
#print axioms Rc.CircuitBreaker.halfOpen_single_probe
#print axioms Rc.JsonParse.parse_total
#print axioms Rc.UrlParse.normalize_idempotent
#print axioms Rc.DerSigParse.parse_encodeDerSig
#print axioms Rc.Base64.decode_encode_std
#print axioms Rc.HtmlEscape.unescape_escape_roundtrip
#print axioms Rc.ShellQuote.unquote_quote_roundtrip
#print axioms Rc.ShellQuote.buildCommand_words_roundtrip
#print axioms Rc.TarParse.bad_checksum_rejected
#print axioms Rc.RetentionPolicy.sweep_idempotent
#print axioms Rc.AuthzPolicyData.no_row_denies
#print axioms Rc.StateEncode.decode_encode_snapshot

-- Executable integration: real shim wiring + server core.
#print axioms Rc.RealShim.sigCode_int
#print axioms Rc.ServerCore.health_always_200
#print axioms Rc.ServerCore.headers_always_present
#print axioms Rc.ServerCore.denied_never_501
