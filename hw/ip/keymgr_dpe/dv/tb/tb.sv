// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0

module tb;
  import uvm_pkg::*;
  import dv_utils_pkg::*;
  import keymgr_dpe_env_pkg::*;
  import keymgr_dpe_test_pkg::*;
  import keymgr_dpe_reg_pkg::NumAlerts;
  import keymgr_dpe_pkg::KdfEngineBoth;

  `include "uvm_macros.svh"
  `include "dv_macros.svh"

  wire clk;
  wire rst_n;
  wire rst_shadowed_n;

  // Operation done interrupt from keymgr_dpe
  wire                          intr_op_done;
  wire [NUM_MAX_INTERRUPTS-1:0] interrupts;
  assign interrupts = NUM_MAX_INTERRUPTS'(intr_op_done);

  // Alert interface to keymgr_dpe
  wire prim_alert_pkg::alert_rx_t [NumAlerts-1:0] alert_rx;
  wire prim_alert_pkg::alert_tx_t [NumAlerts-1:0] alert_tx;

  clk_rst_if      clk_rst_if (.clk(clk), .rst_n(rst_n));
  rst_shadowed_if rst_shadowed_if (.rst_n(rst_n), .rst_shadowed_n(rst_shadowed_n));
  keymgr_dpe_if   keymgr_dpe_if(.clk(clk), .rst_n(rst_n));

  pins_if #(NUM_MAX_INTERRUPTS) intr_if (interrupts);

  for (genvar k = 0; k < NumAlerts; k++) begin : gen_alert_if
    alert_if alert_if (
      .clk      (clk),
      .rst_n    (rst_n),
      .alert_tx (alert_tx[k]),
      .alert_rx (alert_rx[k])
    );
  end

  `INSTANTIATE_TL_IF_DEFAULT(clk, rst_n)

  keymgr_dpe #(
    .NumInstHwSlot      (DvNumInstHwSlot),
    .NumBootStages      (DvBootStages),
    .NumRomDigestInputs (DvNumRomDigestInputs),
    .KdfEngineSel       (KdfEngineBoth)
  ) dut (
    .clk_i                (clk),
    .rst_ni               (rst_n),
    .rst_shadowed_ni      (rst_shadowed_n),
    .clk_edn_i            (keymgr_dpe_if.edn_clk),
    .rst_edn_ni           (keymgr_dpe_if.edn_rst_n),
    .aes_key_o            (keymgr_dpe_if.aes_key),
    .otbn_key_o           (keymgr_dpe_if.otbn_key),
    .hmac_key_o           (keymgr_dpe_if.hmac_key),
    .kmac_key_o           (keymgr_dpe_if.kmac_key),
    .kmac_app_o           (keymgr_dpe_if.kmac_req),
    .kmac_app_i           (keymgr_dpe_if.kmac_rsp),
    .kmac_sensitive_key_o (),
    .otbn_app_o           (keymgr_dpe_if.otbn_req),
    .otbn_app_i           (keymgr_dpe_if.otbn_rsp),
    .otbn_sensitive_key_o (), // Connect to HKDF agent once it exists.
    .kmac_en_masking_i    (1'b1),
    .lc_keymgr_en_i       (keymgr_dpe_if.keymgr_dpe_en),
    .lc_keymgr_div_i      (keymgr_dpe_if.keymgr_dpe_div),
    .creator_root_key_i   (keymgr_dpe_if.creator_root_key),
    .secondary_root_key_i (keymgr_dpe_if.secondary_root_key),
    .creator_seed_i       (keymgr_dpe_if.creator_seed),
    .owner_seed_i         (keymgr_dpe_if.owner_seed),
    .device_id_i          (keymgr_dpe_if.otp_device_id),
    .field_entropy_i      (keymgr_dpe_if.field_entropy),
    .rom_digest_i         (keymgr_dpe_if.rom_digests),
    .edn_o                (keymgr_dpe_if.edn_if[0].req),
    .edn_i                ({keymgr_dpe_if.edn_if[0].ack, keymgr_dpe_if.edn_if[0].d_data}),
    .intr_op_done_o       (intr_op_done),
    .alert_rx_i           (alert_rx),
    .alert_tx_o           (alert_tx),
    .tl_i                 (tl_h2d),
    .tl_o                 (tl_d2h)
  );

  bind dut.u_ctrl keymgr_dpe_ctrl_if u_if (.clk_i, .rst_ni);

  // Enable the PRNG to track its updates for the EDN assertion.
  assign keymgr_dpe_if.lfsr_en = dut.lfsr_en;

  // Connect alert pins to alert interface and register VIFs in config_db
  for (genvar i = 0; i < NumAlerts; i++) begin : gen_connect_alert_if
    initial begin
      automatic string agent_path = $sformatf("*.env.m_alert_agent_%0s", LIST_OF_ALERTS[i]);
      uvm_config_db#(virtual alert_if)::set(null, agent_path, "vif", gen_alert_if[i].alert_if);
    end
  end

  assign keymgr_dpe_if.internal_key_slots = dut.u_ctrl.key_slots_q;

  // Latency of the key check
  //
  // u_checks flops the check result of each key share, so `key_vld` reaches the rest of the DUT
  // one cycle after the key. The DUT only uses `key_vld` while a KDF operation runs, and the
  // source key is applied before the operation starts to use it. The flop is invisible to the
  // rest of the DUT if `key_vld` equals the undelayed check in every cycle the DUT uses it.
  // KeyVldLatencyInvisible_A checks exactly that. KeyInvalidDecoyData_A checks the consequence on
  // the KMAC interface.
  //
  // To check that the test notices a latency that is too long, add +key_vld_extra_delay=<n>
  // (n > 0) and run keymgr_dpe_invalid_key. This delays `key_vld` by n more cycles. From n = 1 on,
  // KeyVldLatencyInvisible_A is expected to fail; from n = 2 on, KeyInvalidDecoyData_A as well.
  localparam int unsigned MaxKeyVldExtraDelay = 8;

  int unsigned key_vld_extra_delay;
  logic key_vld_undelayed;
  logic key_vld_rtl;
  logic key_vld_dly;
  logic key_vld_used;
  logic [MaxKeyVldExtraDelay-1:0] key_vld_pipe;

  // The result of the key check without the flop
  assign key_vld_undelayed = &dut.u_checks.key_chk_d;

  // The result of the key check as computed by the RTL. It is taken from the flops, so that the
  // force below does not change it.
  assign key_vld_rtl = &dut.u_checks.key_chk_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) key_vld_pipe <= '0;
    else        key_vld_pipe <= {key_vld_pipe[MaxKeyVldExtraDelay-2:0], key_vld_rtl};
  end

  assign key_vld_dly = (key_vld_extra_delay == 0) ? key_vld_rtl :
                                                    key_vld_pipe[key_vld_extra_delay - 1];

  // The cycles in which the DUT uses `key_vld`: while the KMAC interface sends the data of an
  // advance or generate operation, and while DEBUG.invalid_key samples it.
  assign key_vld_used = (dut.u_kmac_if.valid && (dut.adv_en || dut.gen_en)) ||
                        dut.hw2reg.debug.invalid_key.de;

  initial begin
    void'($value$plusargs("key_vld_extra_delay=%d", key_vld_extra_delay));
    if (key_vld_extra_delay > MaxKeyVldExtraDelay) begin
      `uvm_fatal("tb", $sformatf("+key_vld_extra_delay=%0d exceeds the maximum of %0d",
                                 key_vld_extra_delay, MaxKeyVldExtraDelay))
    end
    if (key_vld_extra_delay > 0) begin
      `uvm_info("tb", $sformatf("Delay key_vld by %0d more cycle(s)", key_vld_extra_delay),
                UVM_LOW)
      force dut.key_vld = key_vld_dly;
    end
  end

  // Wherever the DUT uses `key_vld`, it equals the undelayed result of the key check.
  KeyVldLatencyInvisible_A: assert property (@(posedge clk) disable iff (!rst_n)
      key_vld_used |-> dut.key_vld == key_vld_undelayed)
    else `uvm_error("tb", $sformatf({"key_vld (%0b) is used while it differs from the ",
                                     "undelayed key check (%0b)"},
                                    dut.key_vld, key_vld_undelayed))

  // While the key check fails, every beat of an advance or generate operation on the KMAC
  // interface carries decoy data, including the first one.
  KeyInvalidDecoyData_A: assert property (@(posedge clk) disable iff (!rst_n)
      dut.u_kmac_if.valid && (dut.adv_en || dut.gen_en) && !key_vld_undelayed |->
      dut.u_kmac_if.kmac_data_o.data_s0 == dut.u_kmac_if.decoy_data)
    else `uvm_error("tb", "The KMAC interface sends real data although the key check fails")

  // TEMP: A KDF digest that fails the share check never becomes visible
  //
  // keymgr_dpe_ctrl checks the lower InternalKeyWidth bits of each digest share and flops the
  // result (digest_check_q). A digest that fails the check must not be written into a key slot,
  // a sideload slot or the SW output registers, not even for the cycle before the fault wipes
  // them. keymgr_dpe_invalid_digest provokes such a digest.
  logic kdf_digest_invalid;
  assign kdf_digest_invalid = !keymgr_dpe_pkg::valid_key_chk(dut.u_ctrl.kmac_data_i[0]) ||
                              !keymgr_dpe_pkg::valid_key_chk(dut.u_ctrl.kmac_data_i[1]);

  // Generate operations write the sideload slots and the SW output registers on data_valid.
  InvalidDigestNotOutput_A: assert property (@(posedge clk) disable iff (!rst_n)
      dut.data_valid |-> !kdf_digest_invalid)
    else `uvm_error("tb", "A generate operation outputs a KDF digest that fails the share check")

  // Advance operations store the digest in the destination slot.
  InvalidDigestNotStored_A: assert property (@(posedge clk) disable iff (!rst_n)
      dut.u_ctrl.update_sel == keymgr_dpe_pkg::SlotLoadFromKmac |-> !kdf_digest_invalid)
    else `uvm_error("tb", "An advance operation stores a KDF digest that fails the share check")

  // End-to-end: no sideload slot presents a valid key with an all-zero or all-one share. The KDF
  // key that kmac_key_o carries during an operation is not a sideload slot and not checked here.
  `define TB_SIDELOAD_KEY_CHK(NAME, INST)                                                   \
    NAME: assert property (@(posedge clk) disable iff (!rst_n)                              \
        dut.u_sideload_ctrl.INST.valid_o |->                                                \
        ((|dut.u_sideload_ctrl.INST.key_o[0]) && !(&dut.u_sideload_ctrl.INST.key_o[0]) &&  \
         (|dut.u_sideload_ctrl.INST.key_o[1]) && !(&dut.u_sideload_ctrl.INST.key_o[1])))   \
      else `uvm_error("tb", `"INST presents a valid key with an all-zero or all-one share`")

  `TB_SIDELOAD_KEY_CHK(SideloadAesKeyValid_A, u_aes_key)
  `TB_SIDELOAD_KEY_CHK(SideloadKmacKeyValid_A, u_kmac_key)
  `TB_SIDELOAD_KEY_CHK(SideloadOtbnKeyValid_A, u_otbn_key)
  `TB_SIDELOAD_KEY_CHK(SideloadHmacKeyValid_A, u_hmac_key)
  `undef TB_SIDELOAD_KEY_CHK

  initial begin
    // Drive clk and rst_n from clk_rst_if.
    clk_rst_if.set_active();

    // Set all the interface handles in config_db for their respective agents.
    uvm_config_db#(virtual clk_rst_if)::set(null, "*.env", "clk_rst_vif", clk_rst_if);
    uvm_config_db#(virtual rst_shadowed_if)::set(null,
                                                 "*.env",
                                                 "rst_shadowed_vif",
                                                 rst_shadowed_if);
    uvm_config_db#(virtual keymgr_dpe_ctrl_if)::set(null,
                                                    "*.env",
                                                    "keymgr_dpe_ctrl_vif",
                                                    dut.u_ctrl.u_if);
    uvm_config_db#(virtual keymgr_dpe_if)::set(null, "*.env", "keymgr_dpe_vif", keymgr_dpe_if);
    uvm_config_db#(intr_vif)::set(null, "*.env", "intr_vif", intr_if);
    uvm_config_db#(virtual tl_if)::set(null, "*.env.m_tl_agent*", "vif", tl_if);

    run_test();
  end
endmodule
