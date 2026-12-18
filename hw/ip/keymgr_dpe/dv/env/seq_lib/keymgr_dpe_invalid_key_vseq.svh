// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

// Check that advance and generate operations are rejected when one share of the source key is all
// zeros or all ones, i.e. when the key check in keymgr_dpe_input_checks fails.
//
// The DUT cannot derive such a key itself, so the sequence stores it into the source slot through
// a backdoor, both in the DUT and in the scoreboard model. The scoreboard then predicts
// ERR_CODE.invalid_kmac_input, DEBUG.invalid_key and decoy data on the KMAC interface. This
// sequence additionally checks the operation status and that an advance stores no child.
//
// Operations with an intact key are interleaved, to check that an earlier invalid key does not
// leak into later operations.
//
// tb.sv checks the cycle-level timing of the key check while this sequence runs.
class keymgr_dpe_invalid_key_vseq extends keymgr_dpe_base_vseq;
  `uvm_object_utils(keymgr_dpe_invalid_key_vseq)
  `uvm_object_new

  // Max key version stored into the source slot. Generate operations stay at or below it, so that
  // a key version error never hides the key error.
  localparam int unsigned MaxKeyVer = 4;

  // Overrides the constraint of the same name in dv_base_vseq.
  constraint num_trans_c {
    num_trans inside {[10:20]};
  }

  // The source slot may derive children and keys. Its children keep their parent.
  constraint set_policy_c {
    policy.allow_child == 1;
    policy.exportable == 0;
    policy.retain_parent == 1;
    policy.allow_keygen == 1;
  }

  // Source and destination slot of all operations after the initial advances
  int unsigned test_src_slot;
  int unsigned test_dst_slot;

  // The intact key of the source slot while it holds an invalid one
  keymgr_dpe_env_pkg::internal_key_shares_t saved_key;

  // Load the UDS and derive test_src_slot from it, with the policy above. test_dst_slot is empty.
  virtual task setup_src_slot();
    // Load the UDS into slot 0.
    src_slot = 0;
    dst_slot = 0;
    keymgr_dpe_advance(.max_key_ver(MaxKeyVer));
    `DV_CHECK_EQ(current_state, keymgr_dpe_pkg::StWorkDpeAvailable)

    // Derive a source slot with the policy above. The UDS policy may not allow generate
    // operations.
    if (keymgr_dpe_pkg::DEFAULT_UDS_POLICY.retain_parent) begin
      dst_slot = 1;
    end
    keymgr_dpe_advance(.max_key_ver(MaxKeyVer));
    test_src_slot = dst_slot;
    test_dst_slot = dst_slot + 1;
    `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[test_src_slot].valid, 1)
  endtask

  task body();
    setup_src_slot();

    for (int unsigned i = 0; i < num_trans; i++) begin
      bit bad_key;
      bit do_advance;

      src_slot = test_src_slot;
      dst_slot = test_dst_slot;
      bad_key = ($urandom_range(0, 3) != 0);
      // A successful advance fills the destination slot, which blocks the next advances. Only
      // advance with an invalid key, which must leave the destination slot empty.
      do_advance = bad_key && $urandom_range(0, 1);

      `uvm_info(`gfn,
                $sformatf("Transaction %0d/%0d: %0s with %0s key", i + 1, num_trans,
                          do_advance ? "advance" : "generate", bad_key ? "an invalid" : "a valid"),
                UVM_LOW)

      if (bad_key) corrupt_src_key();

      if (do_advance) begin
        keymgr_dpe_advance(.wait_done(!bad_key), .max_key_ver(MaxKeyVer));
      end else begin
        `DV_CHECK_MEMBER_RANDOMIZE_FATAL(gen_operation)
        `DV_CHECK_MEMBER_RANDOMIZE_FATAL(key_dest)
        keymgr_dpe_generate(.operation(gen_operation), .key_dest(key_dest),
                            .key_version($urandom_range(0, MaxKeyVer)), .wait_done(!bad_key));
      end

      if (bad_key) begin
        wait_op_done_invalid_key(do_advance);
        set_src_key(saved_key);
      end
      if (!do_advance && $urandom_range(0, 1)) keymgr_dpe_rd_clr();
    end

    // The source slot must still derive a child after all the rejected operations.
    src_slot = test_src_slot;
    dst_slot = test_dst_slot;
    keymgr_dpe_advance(.max_key_ver(MaxKeyVer));
    `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[test_dst_slot].valid, 1)
  endtask : body

  // Replace one share of the key in the source slot with all zeros or all ones. The intact key
  // goes to saved_key.
  virtual task corrupt_src_key();
    keymgr_dpe_env_pkg::internal_key_shares_t bad_key;
    int unsigned share = $urandom_range(0, keymgr_dpe_pkg::Shares - 1);
    bit all_ones = $urandom_range(0, 1);

    saved_key = cfg.keymgr_dpe_ctrl_vif.get_key_of_slot(src_slot);
    bad_key = saved_key;
    bad_key[share] = all_ones ? '1 : '0;
    `uvm_info(`gfn,
              $sformatf("Set share %0d of the key in slot %0d to all %0s", share, src_slot,
                        all_ones ? "ones" : "zeros"),
              UVM_LOW)
    set_src_key(bad_key);
  endtask

  // Store a key into the source slot, both in the DUT and in the scoreboard model.
  virtual task set_src_key(keymgr_dpe_env_pkg::internal_key_shares_t key);
    cfg.keymgr_dpe_ctrl_vif.set_key_of_slot(src_slot, key);
    cfg.scb.current_internal_key[src_slot].key = key;
  endtask

  // Wait for an operation with an invalid source key to finish and check that it failed with
  // the expected error. Clear the error and the interrupt afterwards.
  virtual task wait_op_done_invalid_key(bit is_advance);
    bit [TL_DW-1:0] rd_val;

    csr_spinwait(.ptr(ral.op_status.status), .exp_data(keymgr_dpe_pkg::OpWip),
                 .compare_op(CompareOpNe), .spinwait_delay_ns($urandom_range(2, 100)));
    `DV_CHECK_EQ(`gmv(ral.op_status.status), keymgr_dpe_pkg::OpDoneFail)
    check_interrupts(.interrupts(1 << IntrOpDone), .check_set(1));

    read_current_state();
    `DV_CHECK_EQ(current_state, keymgr_dpe_pkg::StWorkDpeAvailable)

    // The scoreboard checks the read data as well.
    csr_rd(.ptr(ral.err_code), .value(rd_val));
    `DV_CHECK_EQ(rd_val, TL_DW'(1) << keymgr_dpe_pkg::ErrInvalidIn)
    csr_wr(.ptr(ral.err_code), .value(rd_val));

    csr_rd(.ptr(ral.fault_status), .value(rd_val));
    `DV_CHECK_EQ(rd_val, 0)

    csr_rd(.ptr(ral.debug), .value(rd_val));
    `DV_CHECK_EQ(get_field_val(ral.debug.invalid_key, rd_val), 1)
    // DEBUG is w0c
    csr_wr(.ptr(ral.debug), .value(~rd_val));

    csr_rd(.ptr(ral.intr_state), .value(rd_val));
    if (rd_val != 0) csr_wr(.ptr(ral.intr_state), .value(rd_val));

    if (is_advance) begin
      `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[dst_slot].valid, 0,
                   "An advance with an invalid key stored a child")
    end
  endtask : wait_op_done_invalid_key

endclass : keymgr_dpe_invalid_key_vseq
