// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// An interface that should be bound into an instance of keymgr_dpe_ctrl (and can access RTL signals
// through upwards hierarchical references).
interface keymgr_dpe_ctrl_if (input clk_i, input rst_ni);
  import uvm_pkg::*;

  // Function to access the key of one slot via backdoor.
  // Required to load the UDS after XORing with generated randomness.
  function automatic keymgr_dpe_env_pkg::internal_key_shares_t get_key_of_slot(int unsigned slot);
    import keymgr_dpe_env_pkg::DvNumInstHwSlot;

    // Check that the slot index is in range. The key_slots_q array has length DvNumInstHwSlot,
    // which is a global parameter.
    if (slot >= DvNumInstHwSlot) begin
      `uvm_error($sformatf("%m"),
                 $sformatf("Slot index out of range: index is %0d but DvNumInstHwSlot is %0d",
                           slot, DvNumInstHwSlot))
      return '0;
    end

    // This is an upwards hierarchical reference through the keymgr_dpe_ctrl module (into an
    // instance of which this interface is bound)
    return keymgr_dpe_ctrl.key_slots_q[slot].key;
  endfunction

  ////////////////////////////////////////////////////////////////////////////////////////////////
  // TEMP: fault injection for the SLOT_UPDATE.CTRL.CONSISTENCY countermeasure.
  ////////////////////////////////////////////////////////////////////////////////////////////////

  typedef keymgr_dpe_pkg::keymgr_dpe_slot_t [keymgr_dpe_env_pkg::DvNumInstHwSlot-1:0] slots_t;

  // Copy of the slots that is forced onto key_slots_q while an injection is active.
  slots_t key_slots_corrupt;

  // Sticky flags that record which internal error fired. Cleared by reset or clear_seen_flags().
  bit seen_err_write_in_occ_slot;
  bit seen_err_verify_slot_failed;
  bit seen_slot_update_err;

  always @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      seen_err_write_in_occ_slot  <= 1'b0;
      seen_err_verify_slot_failed <= 1'b0;
      seen_slot_update_err        <= 1'b0;
    end else begin
      if (keymgr_dpe_ctrl.err_write_in_occ_slot)     seen_err_write_in_occ_slot  <= 1'b1;
      if (keymgr_dpe_ctrl.err_verify_slot_failed)    seen_err_verify_slot_failed <= 1'b1;
      if (keymgr_dpe_ctrl.slot_update_err)           seen_slot_update_err        <= 1'b1;
    end
  end

  function automatic void clear_seen_flags();
    seen_err_write_in_occ_slot  = 1'b0;
    seen_err_verify_slot_failed = 1'b0;
    seen_slot_update_err        = 1'b0;
  endfunction

  // Hold key_slots_q at key_slots_corrupt for the current cycle (from a negedge to the next
  // negedge). After the release the flops keep the corrupted value until they are written again.
  task automatic force_slots_for_one_cycle();
    force keymgr_dpe_ctrl.key_slots_q = key_slots_corrupt;
    @(negedge clk_i);
    release keymgr_dpe_ctrl.key_slots_q;
  endtask

  // Case 1: the destination slot is occupied when the digest is stored.
  // Waits for the AdvStore cycle (the slot MUX selects SlotLoadFromKmac) and sets the valid bit of
  // the destination slot. This models a glitched erase (in-place advance) or a destination that
  // became valid during the operation (retain_parent = 1).
  task automatic inject_occupied_dst(int unsigned slot);
    bit write_blocked;

    do @(negedge clk_i);
    while (!(keymgr_dpe_ctrl.op_update && keymgr_dpe_ctrl.write_kmac_digest));

    `uvm_info("keymgr_dpe_ctrl_if", $sformatf("AdvStore reached, slot[%0d] = %p",
              slot, keymgr_dpe_ctrl.key_slots_q[slot]), UVM_LOW)

    // Without injection the destination must be empty here, otherwise the test is not meaningful.
    if (keymgr_dpe_ctrl.key_slots_q[slot].valid) begin
      `uvm_error("keymgr_dpe_ctrl_if", $sformatf("slot %0d is already valid in AdvStore", slot))
    end
    if (keymgr_dpe_ctrl.update_sel != keymgr_dpe_pkg::SlotLoadFromKmac) begin
      `uvm_error("keymgr_dpe_ctrl_if",
                 $sformatf("Expected SlotLoadFromKmac in AdvStore, got %s",
                           keymgr_dpe_ctrl.update_sel.name()))
    end

    key_slots_corrupt = keymgr_dpe_ctrl.key_slots_q;
    key_slots_corrupt[slot].valid = 1'b1;
    fork
      force_slots_for_one_cycle();
      begin
        // Sample at the posedge before the flops update: the MUX must not pass the digest through.
        @(posedge clk_i);
        write_blocked = keymgr_dpe_ctrl.key_slots_d[slot] == key_slots_corrupt[slot];
      end
    join

    if (!write_blocked) begin
      `uvm_error("keymgr_dpe_ctrl_if", "Digest was written into an occupied slot")
    end
    `uvm_info("keymgr_dpe_ctrl_if", "Injected occupied destination in AdvStore", UVM_LOW)
  endtask

  // Case 2: the written slot does not match the digest / expected metadata in AdvVerify.
  // `field` selects what is corrupted:
  //   0: key share 0, 1: max_key_version, 2: boot_stage, 3: key_policy, 4: valid
  // Only the lower `VerifyKeyWidth` bits of key share 0 are verified by the RTL, so the key
  // corruption is restricted to these bits. Key share 1 is not verified at all.
  task automatic inject_verify_mismatch(int unsigned slot, int unsigned field);
    keymgr_dpe_pkg::keymgr_dpe_slot_t s;

    do @(negedge clk_i);
    while (!keymgr_dpe_ctrl.verify_slot);

    `uvm_info("keymgr_dpe_ctrl_if", $sformatf("AdvVerify reached, slot[%0d] = %p",
              slot, keymgr_dpe_ctrl.key_slots_q[slot]), UVM_LOW)

    // Without injection the check must pass, otherwise the test is not meaningful.
    if (keymgr_dpe_ctrl.err_verify_slot_failed) begin
      `uvm_error("keymgr_dpe_ctrl_if", "err_verify_slot_failed set before the injection")
    end
    if (keymgr_dpe_ctrl.wr_context_from_kmac != keymgr_dpe_ctrl.key_slots_q[slot]) begin
      `uvm_error("keymgr_dpe_ctrl_if", "Written slot does not match the digest before injection")
    end

    key_slots_corrupt = keymgr_dpe_ctrl.key_slots_q;
    s = key_slots_corrupt[slot];
    case (field)
      0: s.key[0][$urandom_range(keymgr_dpe_ctrl.VerifyKeyWidth-1, 0)] ^= 1'b1;
      1: s.max_key_version[$urandom_range(keymgr_dpe_pkg::KeyVersionWidth-1, 0)] ^= 1'b1;
      2: s.boot_stage = keymgr_dpe_pkg::keymgr_dpe_boot_stage_e'(s.boot_stage ^ 1);
      3: begin
        logic [$bits(keymgr_dpe_pkg::keymgr_dpe_policy_t)-1:0] pol;
        pol = s.key_policy;
        pol[$urandom_range($bits(pol)-1, 0)] ^= 1'b1;
        s.key_policy = pol;
      end
      4: s.valid = 1'b0;
      default: `uvm_fatal("keymgr_dpe_ctrl_if", $sformatf("Bad field %0d", field))
    endcase
    key_slots_corrupt[slot] = s;
    force_slots_for_one_cycle();
    `uvm_info("keymgr_dpe_ctrl_if",
              $sformatf("Injected verify mismatch (field %0d) in AdvVerify", field), UVM_LOW)
  endtask

  // The value forced onto key_slots_q by set_key_of_slot. A force cannot read an automatic
  // variable, so it lives here.
  keymgr_dpe_pkg::keymgr_dpe_slot_t [keymgr_dpe_env_pkg::DvNumInstHwSlot-1:0] forced_key_slots;

  // Store a key into one slot via backdoor, as if the DUT had stored it there. Only call this while
  // no operation is running.
  //
  // The slot register is forced over one rising edge, so that its next value is computed from the
  // forced one. After the release, the register keeps the key until the DUT writes the slot again.
  task automatic set_key_of_slot(int unsigned slot,
                                 keymgr_dpe_env_pkg::internal_key_shares_t key);
    import keymgr_dpe_env_pkg::DvNumInstHwSlot;

    if (slot >= DvNumInstHwSlot) begin
      `uvm_error($sformatf("%m"),
                 $sformatf("Slot index out of range: index is %0d but DvNumInstHwSlot is %0d",
                           slot, DvNumInstHwSlot))
      return;
    end

    @(negedge clk_i);
    forced_key_slots = keymgr_dpe_ctrl.key_slots_q;
    forced_key_slots[slot].key = key;
    force keymgr_dpe_ctrl.key_slots_q = forced_key_slots;
    @(negedge clk_i);
    release keymgr_dpe_ctrl.key_slots_q;
    @(posedge clk_i);

    if (keymgr_dpe_ctrl.key_slots_q[slot].key !== key) begin
      `uvm_error($sformatf("%m"), $sformatf("Slot %0d did not keep the key written by backdoor",
                                            slot))
    end
  endtask
endinterface
