// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

// TEMP: directed test for the SLOT_UPDATE.CTRL.CONSISTENCY countermeasure.
//
// Plusargs:
//   +slot_update_err=occ     Set the destination valid bit in AdvStore (write into occupied slot)
//   +slot_update_err=verify  Corrupt the written slot in AdvVerify (verify mismatch)
//   +inplace=0|1             Advance in place (retain_parent = 0) or into another slot
//   +verify_field=0..4       What to corrupt for `verify` (see keymgr_dpe_ctrl_if)
// Anything not given is randomized.
class keymgr_dpe_slot_update_vseq extends keymgr_dpe_base_vseq;
  `uvm_object_utils(keymgr_dpe_slot_update_vseq)
  `uvm_object_new

  typedef enum {ErrOccupied, ErrVerify} slot_update_err_e;

  rand slot_update_err_e err_kind;
  rand bit               inplace;
  rand int unsigned      verify_field;

  constraint verify_field_c { verify_field inside {[0:4]}; }

  constraint policy_c {
    policy.allow_child   == 1;
    policy.allow_keygen  == 1;
    policy.exportable    == 0;
  }

  // The test randomizes the vseq before it starts; plusargs override the randomized values.
  virtual task pre_start();
    string s;
    int    v;
    super.pre_start();
    expect_fatal_alerts = 1;

    if ($value$plusargs("slot_update_err=%s", s)) begin
      case (s)
        "occ":    err_kind = ErrOccupied;
        "verify": err_kind = ErrVerify;
        default:  `uvm_fatal(`gfn, $sformatf("Unknown +slot_update_err=%s", s))
      endcase
    end
    if ($value$plusargs("inplace=%d", v)) inplace = v;
    if ($value$plusargs("verify_field=%d", v)) verify_field = v;
  endtask

  // Called by dut_init() right after the reset. body() disables the scoreboard and the interface
  // checks for the fault injection, and post_start() resets the DUT and runs keymgr_dpe_init()
  // again. Re-enable the checks after that reset, since keymgr_dpe_init() relies on the
  // scoreboard to update the RAL mirror (e.g. op_status for the ops issued before the init).
  virtual task op_before_enable_keymgr();
    cfg.en_scb = 1;
    cfg.keymgr_dpe_vif.en_chk = 1;
    super.op_before_enable_keymgr();
  endtask

  task body();
    bit [TL_DW-1:0] exp_fault;
    bit [TL_DW-1:0] rd_val;

    `uvm_info(`gfn, $sformatf("SLOT_UPDATE test: err_kind %s inplace %0d verify_field %0d",
                              err_kind.name(), inplace, verify_field), UVM_LOW)

    // 1. Load the UDS into slot 0 (DEFAULT_UDS_POLICY: retain_parent = 0).
    src_slot = 0;
    dst_slot = 0;
    policy.retain_parent = 0;
    keymgr_dpe_advance();
    `DV_CHECK_EQ(current_state, keymgr_dpe_pkg::StWorkDpeAvailable)
    `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[0].valid, 1)

    // 2. Good in-place advance of slot 0, which also sets the policy of slot 0 for step 3:
    //    retain_parent = 0 for an in-place advance, 1 for an advance into slot 1.
    //    This also shows that an advance without injection does not raise the fault.
    policy.retain_parent = !inplace;
    keymgr_dpe_advance();
    `DV_CHECK_EQ(current_state, keymgr_dpe_pkg::StWorkDpeAvailable)
    `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[0].valid, 1)
    `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[0].key_policy.retain_parent, !inplace)
    csr_rd_check(.ptr(ral.fault_status), .compare_value(0));
    `DV_CHECK_EQ(cfg.keymgr_dpe_ctrl_vif.seen_slot_update_err, 0)

    // 3. Valid advance with fault injection.
    src_slot = 0;
    dst_slot = inplace ? 0 : 1;
    if (!inplace) `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[1].valid, 0)

    // From here on the scoreboard cannot predict the DUT, so all checks are done here.
    // The key checks in keymgr_dpe_if rely on the scoreboard to mark the KDF key as expected, so
    // they must be disabled together with it.
    cfg.en_scb = 0;
    cfg.keymgr_dpe_vif.en_chk = 0;
    cfg.keymgr_dpe_ctrl_vif.clear_seen_flags();

    fork
      begin
        case (err_kind)
          ErrOccupied: begin
            `DV_SPINWAIT(cfg.keymgr_dpe_ctrl_vif.inject_occupied_dst(dst_slot);,
                         "Never reached AdvStore", 200_000)
          end
          ErrVerify: begin
            `DV_SPINWAIT(cfg.keymgr_dpe_ctrl_vif.inject_verify_mismatch(dst_slot, verify_field);,
                         "Never reached AdvVerify", 200_000)
          end
          default: `uvm_fatal(`gfn, "unreachable")
        endcase
      end
      keymgr_dpe_advance(.wait_done(0));
    join

    // 4. Check that the right internal check fired and that it was not the other one.
    cfg.clk_rst_vif.wait_clks(2);
    case (err_kind)
      ErrOccupied: begin
        `DV_CHECK_EQ(cfg.keymgr_dpe_ctrl_vif.seen_err_write_in_occ_slot, 1)
        // The blocked write also makes the read back mismatch, so the verify check may fire too.
      end
      ErrVerify: begin
        `DV_CHECK_EQ(cfg.keymgr_dpe_ctrl_vif.seen_err_verify_slot_failed, 1)
        `DV_CHECK_EQ(cfg.keymgr_dpe_ctrl_vif.seen_err_write_in_occ_slot, 0)
      end
      default: ;
    endcase
    `DV_CHECK_EQ(cfg.keymgr_dpe_ctrl_vif.seen_slot_update_err, 1)

    // 5. Check the SW visible effects: op fails, FAULT_STATUS.SLOT_UPDATE (only), fatal alert,
    //    Invalid state, and all slots are wiped.
    csr_spinwait(.ptr(ral.op_status.status), .exp_data(keymgr_dpe_pkg::OpWip),
                 .compare_op(CompareOpNe));
    csr_rd_check(.ptr(ral.op_status.status), .compare_value(keymgr_dpe_pkg::OpDoneFail));

    exp_fault = 1 << keymgr_dpe_pkg::FaultSlotUpdate;
    csr_rd(.ptr(ral.fault_status), .value(rd_val));
    `uvm_info(`gfn, $sformatf("FAULT_STATUS = 0x%0h (expected 0x%0h)", rd_val, exp_fault),
              UVM_LOW)
    `DV_CHECK_EQ(rd_val, exp_fault)

    wait_and_check_fatal_alert();

    for (int i = 0; i < keymgr_dpe_env_pkg::DvNumInstHwSlot; i++) begin
      `DV_CHECK_EQ(cfg.keymgr_dpe_vif.internal_key_slots[i].valid, 0,
                   $sformatf("slot %0d still valid after the fault", i))
    end

    check_after_fi();
  endtask : body

endclass : keymgr_dpe_slot_update_vseq
