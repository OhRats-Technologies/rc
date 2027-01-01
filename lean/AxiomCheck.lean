import Rc

/-!
# Axiom audit for the clean RC Lean core

Every key theorem must depend ONLY on standard Lean axioms
(`propext`, `Classical.choice`, `Quot.sound`) plus allowlisted `Rc.FFI`
cryptographic specification axioms. Zero placeholder axioms.
-/

#print axioms Rc.Cap.meet_le_left
#print axioms Rc.Cap.le_trans
#print axioms Rc.encodeAtom_prefix_inj
#print axioms Rc.encodeTagged_tag_inj
#print axioms Rc.Prog.guardedSpawn_causal
#print axioms Rc.Prog.guardedSpawn_persist_fail_aborts
#print axioms Rc.Lock.tofu_once
#print axioms Rc.Lock.generation_monotone
#print axioms Rc.Lock.workspace_immutable
#print axioms Rc.Lock.stale_rejected
#print axioms Rc.Permit.mcp_expired_never_verified
#print axioms Rc.Permit.mcp_requires_owner
#print axioms Rc.Permit.mcp_hash_bound
#print axioms Rc.Permit.mcp_terminal_allows_observe
#print axioms Rc.Permit.control_narrowing_only
#print axioms Rc.Replay.claim_advances
#print axioms Rc.Replay.no_replay_le_watermark
#print axioms Rc.Replay.claim_monotone
#print axioms Rc.Replay.sync_absent_becomes_lost
#print axioms Rc.Replay.terminal_absorbing
#print axioms Rc.Replay.startProg_causal
#print axioms Rc.Lease.single_writer
#print axioms Rc.Lease.managed_never_attachable
#print axioms Rc.Lease.kill_fires_at_most_once
#print axioms Rc.Process.pty_only_attached
#print axioms Rc.Process.managed_never_pty
#print axioms Rc.Journal.bounded_after_append
#print axioms Rc.Journal.read_respects_budget
#print axioms Rc.Journal.cursor_monotone
#print axioms Rc.Control.nonce_unique
#print axioms Rc.Control.key_agreement
#print axioms Rc.Control.seal_open_roundtrip
#print axioms Rc.Control.closed_terminal
#print axioms Rc.Control.oversize_closes
#print axioms Rc.Control.timeout_closes
#print axioms Rc.Lifecycle.unknown_preserves_state
#print axioms Rc.Lifecycle.enroll_never_overwrites_locked
#print axioms Rc.Lifecycle.lockSync_persist_fail_unchanged
#print axioms Rc.Diagnostics.serialize_bounded
#print axioms Rc.Diagnostics.no_arbitrary_keys
#print axioms Rc.Diagnostics.ring_bounded
#print axioms Rc.Qr.narrowPair_never_widens
#print axioms Rc.Qr.httpPart_formatUri_no_secret
#print axioms Rc.Tui.stepTui_selected_lt
#print axioms Rc.Auth.setup_rejected_when_users_exist
#print axioms Rc.Auth.expired_session_never_verified
#print axioms Rc.Auth.revoked_apikey_never_verified
#print axioms Rc.Domain.removeMember_preserves_owner
#print axioms Rc.Domain.deleteDevice_creates_tombstone
#print axioms Rc.Domain.unknown_device_returns_404
#print axioms Rc.OAuthMcp.expired_access_rejected
#print axioms Rc.OAuthMcp.observe_cannot_run
#print axioms Rc.OAuthMcp.terminal_allows_all_tools
#print axioms Rc.ServerRoutes.healthz_200
#print axioms Rc.ServerRoutes.unknown_404
#print axioms Rc.ServerRoutes.unauthenticated_me_401
#print axioms Rc.TerminalGate.offline_never_attaches
#print axioms Rc.TerminalGate.attached_implies_online
#print axioms Rc.Flows.expired_login_never_approved
#print axioms Rc.Flows.consumed_login_never_reused
#print axioms Rc.WebPages.offline_page_no_terminal_btn
#print axioms Rc.Form.urlDecodeBytes_encodeBytes
#print axioms Rc.Form.urlEncode_no_delims
#print axioms Rc.McpRpc.rpcSuccess_id
#print axioms Rc.McpRpc.callToolErr_no_structuredContent
#print axioms Rc.McpSchema.allTools_length
#print axioms Rc.ServerTypes.drawPair_distinct
#print axioms Rc.ServerTypes.resolvePrincipal_user_active
#print axioms Rc.NonceStore.claim_replay_rejected
#print axioms Rc.OAuthMcp.checkAuthCode_ok_facts
#print axioms Rc.WsRelay.encodeFrame_size
#print axioms Rc.AuthCeremony.login_sound
#print axioms Rc.LockWire.decSnapshot_encSnapshot
#print axioms Rc.GrantWire.decMcpGrant_encMcpGrant
#print axioms Rc.Enrollment.pinServerKey_never_overwrites
#print axioms Rc.Flows.configured_https_ignores_host
#print axioms Rc.Json.parseObj_rejects_duplicate_keys
#print axioms Rc.Form.urlDecode_plus_space
#print axioms Rc.Form.urlDecode_pct2B_plus
#print axioms Rc.Permit.mcp_control_key_in_snapshot
#print axioms Rc.OAuthMcp.exchange_failed_consumes_code
#print axioms Rc.Flows.startLoginCode_len_le
#print axioms Rc.Flows.startEnroll_len_le
#print axioms Rc.ServerPolicy.pin_enrollApprove_stepUpSession
#print axioms Rc.ServerPolicy.originAllowed_session_mismatch
#print axioms Rc.ServerPolicy.persistsState_qrStart_false
#print axioms Rc.ServerPolicy.persistsState_enrollStart_false
#print axioms Rc.ServerControl.ensureWorkspaceChain_preserves_existing
