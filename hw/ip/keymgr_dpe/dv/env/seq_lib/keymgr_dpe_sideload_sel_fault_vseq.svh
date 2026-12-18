// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

// Verify the SIDE_LOAD_SEL.CTRL.CONSISTENCY countermeasure.
//
// A sideload key slot that becomes valid without having been selected by a HW generate operation
// must raise FAULT_STATUS.SIDE_CTRL_SEL. This is an asynchronous fault: it is injected while no
// operation is ongoing and must be reported without issuing any further operation.
//
// 1. Load the UDS into slot 0, then derive slot 0 again with a policy that allows key generation.
// 2. Generate a random number of HW keys into random sideload destinations.
// 3. While idle, pick a sideload slot whose valid tracking bit is clear (clear the slot through
//    SIDELOAD_CLEAR if needed) and flip the valid flop of that slot.
// 4. Check that the fatal alert fires, FAULT_STATUS reports only SIDE_CTRL_SEL, all sideload keys
//    are invalid and keymgr_dpe is in the Invalid state.
class keymgr_dpe_sideload_sel_fault_vseq extends keymgr_dpe_base_vseq;
  `uvm_object_utils(keymgr_dpe_sideload_sel_fault_vseq)
  `uvm_object_new

  localparam string SideloadCtrlPath = "tb.dut.u_sideload_ctrl";

  rand int unsigned num_hw_gen;
  rand keymgr_dpe_pkg::keymgr_dpe_sideload_slot_idx_e fi_slot;

  constraint num_hw_gen_c {
    num_hw_gen inside {[0:4]};
  }

  constraint fi_slot_c {
    fi_slot != keymgr_dpe_pkg::LastIdx;
  }

  task body();
    bit [keymgr_dpe_pkg::LastIdx-1:0] tracking;
    bit [keymgr_dpe_pkg::LastIdx-1:0] valids;
    bit keys_en;
    bit sel_err;
    string fi_path;
    bit [TL_DW-1:0] exp_fault;

    // 1. Reset -> Available, then make slot 0 usable for key generation.
    src_slot = 0;
    dst_slot = 0;
    keymgr_dpe_advance();
    `DV_CHECK_EQ_FATAL(current_state, keymgr_dpe_pkg::StWorkDpeAvailable)

    policy = '{allow_keygen:  1'b1,
               retain_parent: 1'b0,
               exportable:    1'b0,
               allow_child:   1'b1};
    keymgr_dpe_advance(.max_key_ver(4));

    // 2. Fill some sideload slots, so the fault is also injected next to valid keys.
    repeat (num_hw_gen) begin
      `DV_CHECK_MEMBER_RANDOMIZE_WITH_FATAL(key_dest, key_dest != keymgr_dpe_pkg::None;)
      keymgr_dpe_generate(.operation(keymgr_dpe_pkg::OpDpeGenHwOut), .key_dest(key_dest),
                          .key_version($urandom_range(0, 4)));
    end

    // 3. Preconditions for the injection.
    // A fault in the Disabled state neither invalidates nor wipes, so stay in Available.
    `DV_CHECK_EQ_FATAL(current_state, keymgr_dpe_pkg::StWorkDpeAvailable)
    // The sideload valids are gated by keys_en, so the check is only active while it is set.
    // Note: DV_CHECK_* stringify their arguments, so no string literals may be passed to them.
    keys_en = hdl_read({SideloadCtrlPath, ".keys_en"});
    `DV_CHECK_EQ_FATAL(keys_en, 1)

    // The fault is only flagged if the tracking bit of the slot is clear.
    tracking = hdl_read({SideloadCtrlPath, ".valid_tracking_q"});
    if (tracking[fi_slot]) begin
      `uvm_info(`gfn, $sformatf("Clear sideload slot %s before injection", fi_slot.name),
                UVM_MEDIUM)
      csr_wr(.ptr(ral.sideload_clear), .value(slot_to_clr(fi_slot)));
      csr_wr(.ptr(ral.sideload_clear), .value(keymgr_dpe_pkg::SideLoadClrIdle));
      tracking = hdl_read({SideloadCtrlPath, ".valid_tracking_q"});
      `DV_CHECK_EQ_FATAL(tracking[fi_slot], 0)
    end
    sel_err = hdl_read({SideloadCtrlPath, ".sideload_sel_err_o"});
    `DV_CHECK_EQ_FATAL(sel_err, 0)

    // The design behaves unpredictably from here on; check in this sequence only.
    cfg.en_scb = 0;
    cfg.keymgr_dpe_vif.en_chk = 0;
    // With the scoreboard off, auto predict keeps the RAL mirror usable for csr_update.
    ral.default_map.set_auto_predict(1);
    expect_fatal_alerts = 1;

    // Flip the valid flop of the selected slot away from a clock edge. The flop holds the
    // deposited value until the design writes it again, which models a fault on the flop.
    cfg.clk_rst_vif.wait_n_clks(1);
    `uvm_info(`gfn, $sformatf("Inject sideload valid fault into slot %s (tracking %b)",
                              fi_slot.name, tracking), UVM_LOW)
    fi_path = {sideload_key_path(fi_slot), ".valid_q"};
    `DV_CHECK_FATAL(uvm_hdl_deposit(fi_path, 1'b1), fi_path)
    check_fatal_alert_nonblocking("fatal_fault_err");

    // 4. No operation is issued, the fault must be reported on its own.
    cfg.clk_rst_vif.wait_clks(5);
    exp_fault[keymgr_dpe_pkg::FaultSideSel] = 1'b1;
    csr_rd_check(.ptr(ral.fault_status), .compare_value(exp_fault));
    if (cfg.en_cov) cov.fault_status_cg.sample(keymgr_dpe_pkg::FaultSideSel);

    // The fault wipes the sideload keys, including the corrupted one.
    keys_en = hdl_read({SideloadCtrlPath, ".keys_en"});
    valids  = hdl_read({SideloadCtrlPath, ".valids"});
    `DV_CHECK_EQ(keys_en, 0)
    `DV_CHECK_EQ(valids, 0)

    // keymgr_dpe is in Invalid and rejects any further operation.
    check_after_fi();
  endtask : body

  // Hierarchical path of the sideload key instance of a slot.
  function string sideload_key_path(keymgr_dpe_pkg::keymgr_dpe_sideload_slot_idx_e idx);
    case (idx)
      keymgr_dpe_pkg::AesIdx:  return {SideloadCtrlPath, ".u_aes_key"};
      keymgr_dpe_pkg::KmacIdx: return {SideloadCtrlPath, ".u_kmac_key"};
      keymgr_dpe_pkg::OtbnIdx: return {SideloadCtrlPath, ".u_otbn_key"};
      keymgr_dpe_pkg::HmacIdx: return {SideloadCtrlPath, ".u_hmac_key"};
      default: `uvm_fatal(`gfn, $sformatf("Unexpected sideload slot %0d", idx))
    endcase
    return "";
  endfunction

  // SIDELOAD_CLEAR value that clears a slot.
  function keymgr_dpe_pkg::keymgr_dpe_sideload_clr_e slot_to_clr(
      keymgr_dpe_pkg::keymgr_dpe_sideload_slot_idx_e idx);
    case (idx)
      keymgr_dpe_pkg::AesIdx:  return keymgr_dpe_pkg::SideLoadClrAes;
      keymgr_dpe_pkg::KmacIdx: return keymgr_dpe_pkg::SideLoadClrKmac;
      keymgr_dpe_pkg::OtbnIdx: return keymgr_dpe_pkg::SideLoadClrOtbn;
      keymgr_dpe_pkg::HmacIdx: return keymgr_dpe_pkg::SideLoadClrHmac;
      default: `uvm_fatal(`gfn, $sformatf("Unexpected sideload slot %0d", idx))
    endcase
    return keymgr_dpe_pkg::SideLoadClrIdle;
  endfunction

  function uvm_hdl_data_t hdl_read(string path);
    uvm_hdl_data_t val;
    `DV_CHECK_FATAL(uvm_hdl_read(path, val), path)
    return val;
  endfunction

endclass : keymgr_dpe_sideload_sel_fault_vseq
