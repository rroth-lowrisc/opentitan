// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

// TEMP: Check the reaction to a KDF digest in which one share is all zeros or all ones.
//
// The KMAC agent returns such a digest for one advance or generate operation, without flagging a
// KMAC error. The DUT must detect it (FAULT_STATUS.kmac_out), fail the operation, raise the
// fatal alert and move to the invalid state.
//
// tb.sv checks in every cycle that the digest never becomes visible: not in a key slot, not in a
// sideload slot and not in the SW output registers, not even for the cycle before the fault
// wipes them.
class keymgr_dpe_invalid_digest_vseq extends keymgr_dpe_invalid_key_vseq;
  `uvm_object_utils(keymgr_dpe_invalid_digest_vseq)
  `uvm_object_new

  typedef enum int {
    InjectAdvance,
    InjectGenSwOut,
    InjectGenHwOut
  } inject_op_e;

  task body();
    inject_op_e inject_op;
    kmac_pkg::rsp_digest_t bad_digest;
    int unsigned bad_share = $urandom_range(0, 1);
    bit all_ones = $urandom_range(0, 1);
    bit [TL_DW-1:0] rd_val;

    // A constant share is a corrupted digest here, not a KMAC error response.
    cfg.m_kmac_agent_cfg.constant_share_means_error = 1'b0;
    // The fault raises the fatal alert. post_start resets the DUT afterwards.
    expect_fatal_alerts = 1'b1;

    setup_src_slot();

    // Fill some sideload slots, so that a leak replaces a valid key.
    repeat ($urandom_range(2, 5)) begin
      `DV_CHECK_MEMBER_RANDOMIZE_WITH_FATAL(key_dest, key_dest != keymgr_dpe_pkg::None;)
      keymgr_dpe_generate(.operation(keymgr_dpe_pkg::OpDpeGenHwOut), .key_dest(key_dest),
                          .key_version($urandom_range(0, MaxKeyVer)));
    end

    // The next KMAC response carries the corrupted digest.
    inject_op = inject_op_e'($urandom_range(InjectAdvance, InjectGenHwOut));
    `DV_CHECK_STD_RANDOMIZE_FATAL(bad_digest)
    if (bad_share == 0) bad_digest.digest_share0 = all_ones ? '1 : '0;
    else                bad_digest.digest_share1 = all_ones ? '1 : '0;
    `uvm_info(`gfn,
              $sformatf("Corrupt the KDF digest of %s: share %0d is all %0s", inject_op.name,
                        bad_share, all_ones ? "ones" : "zeros"),
              UVM_LOW)
    cfg.m_kmac_agent_cfg.add_user_digest(bad_digest);

    src_slot = test_src_slot;
    dst_slot = test_dst_slot;
    case (inject_op)
      InjectAdvance: begin
        keymgr_dpe_advance(.wait_done(0), .max_key_ver(MaxKeyVer));
      end
      InjectGenSwOut: begin
        keymgr_dpe_generate(.operation(keymgr_dpe_pkg::OpDpeGenSwOut),
                            .key_dest(keymgr_dpe_pkg::None),
                            .key_version($urandom_range(0, MaxKeyVer)), .wait_done(0));
      end
      default: begin
        `DV_CHECK_MEMBER_RANDOMIZE_WITH_FATAL(key_dest, key_dest != keymgr_dpe_pkg::None;)
        keymgr_dpe_generate(.operation(keymgr_dpe_pkg::OpDpeGenHwOut), .key_dest(key_dest),
                            .key_version($urandom_range(0, MaxKeyVer)), .wait_done(0));
      end
    endcase

    csr_spinwait(.ptr(ral.op_status.status), .exp_data(keymgr_dpe_pkg::OpWip),
                 .compare_op(CompareOpNe), .spinwait_delay_ns($urandom_range(2, 100)));
    `DV_CHECK_EQ(`gmv(ral.op_status.status), keymgr_dpe_pkg::OpDoneFail)

    // The scoreboard checks the read data as well.
    csr_rd(.ptr(ral.fault_status), .value(rd_val));
    `DV_CHECK_EQ(rd_val[keymgr_dpe_pkg::FaultKmacOut], 1)
    `DV_CHECK_EQ(rd_val[keymgr_dpe_pkg::FaultKmacOp], 0)

    wait_and_check_fatal_alert();
  endtask : body

endclass : keymgr_dpe_invalid_digest_vseq
