#!/usr/bin/env python3
"""
OCI Volume Clone - local desktop front-end (Windows 11 / Tkinter).

Authors: Ronaldo Takara (toolkit) - clone engine based on the Bash
tool co-authored with Rodrigo Viegas.
Version: 1.0.0

Flow:
  1. Load compartments (discovered dynamically across the tenancy tree)
  2. Pick a compartment and load its instances
  3. Select one or more instances (Ctrl/Shift click)
  4. Build the consolidated clone plan (boot + block volumes, sizes)
  5. Review, tick the confirmation box, and execute

Safety design (same rules as the CLI tool):
  - Dry-run by default: execution requires the confirmation checkbox
    plus a final confirmation dialog.
  - Clone creation is never auto-retried.
  - Existing clone names are detected and skipped.
  - OCIDs are never shown on screen or written to the log pane.
  - Warns when a selected instance is RUNNING (crash-consistent clone).

Requirements: Python 3.10+ (Tkinter included on Windows), OCI CLI
configured (~/.oci/config), jq is NOT required by this front-end.

Run:  py -3 oci-volume-clone-gui.py
"""

import configparser
import json
import os
import queue
import subprocess
import sys
import threading
import tkinter as tk
from datetime import datetime
from tkinter import messagebox, ttk


# ---------------------------------------------------------------- OCI layer

class OciError(Exception):
    pass


def run_oci(args, profile="DEFAULT", retries=3):
    """Run an OCI CLI read command and return parsed JSON.

    Retries are only used for reads; creation calls pass retries=1.
    """
    cmd = ["oci"] + args + ["--profile", profile, "--output", "json"]
    last_error = ""
    for _ in range(retries):
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode == 0:
            return json.loads(proc.stdout) if proc.stdout.strip() else {}
        last_error = proc.stderr.strip()[-500:]
    raise OciError(last_error or "OCI CLI command failed")


def read_tenancy_ocid(profile="DEFAULT"):
    env = os.environ.get("TENANCY_OCID", "").strip()
    if env:
        return env
    config_path = os.path.expanduser(os.path.join("~", ".oci", "config"))
    parser = configparser.ConfigParser()
    if os.path.exists(config_path):
        parser.read(config_path)
        if parser.has_option(profile, "tenancy"):
            return parser.get(profile, "tenancy").strip()
    return ""


def list_compartments(tenancy_ocid, profile="DEFAULT"):
    data = run_oci([
        "iam", "compartment", "list",
        "--compartment-id", tenancy_ocid,
        "--compartment-id-in-subtree", "true",
        "--all",
    ], profile)
    compartments = [{"name": "(root compartment)", "id": tenancy_ocid}]
    for item in data.get("data", []):
        if item.get("lifecycle-state") == "ACTIVE":
            compartments.append({"name": item["name"], "id": item["id"]})
    return compartments


def list_instances(compartment_id, profile="DEFAULT"):
    data = run_oci([
        "compute", "instance", "list",
        "--compartment-id", compartment_id,
        "--all",
    ], profile)
    return [
        {
            "name": item.get("display-name", "unknown"),
            "id": item["id"],
            "state": item.get("lifecycle-state", "UNKNOWN"),
        }
        for item in data.get("data", [])
    ]


def find_boot_volume(instance, compartment_id, profile="DEFAULT"):
    data = run_oci([
        "compute", "instance", "get",
        "--instance-id", instance["id"],
    ], profile).get("data", {})
    boot_id = data.get("boot-volume-id")
    if boot_id:
        return boot_id
    ad = data.get("availability-domain")
    if not ad:
        return None
    attachments = run_oci([
        "compute", "boot-volume-attachment", "list",
        "--compartment-id", compartment_id,
        "--instance-id", instance["id"],
        "--availability-domain", ad,
        "--all",
    ], profile).get("data", [])
    for item in attachments:
        if item.get("lifecycle-state") == "ATTACHED":
            return item.get("boot-volume-id")
    return None


def find_block_volumes(instance, compartment_id, profile="DEFAULT"):
    attachments = run_oci([
        "compute", "volume-attachment", "list",
        "--compartment-id", compartment_id,
        "--instance-id", instance["id"],
        "--all",
    ], profile).get("data", [])
    return [
        item["volume-id"]
        for item in attachments
        if item.get("lifecycle-state") == "ATTACHED"
    ]


def volume_size_gb(kind, volume_id, profile="DEFAULT"):
    if kind == "boot":
        args = ["bv", "boot-volume", "get", "--boot-volume-id", volume_id]
    else:
        args = ["bv", "volume", "get", "--volume-id", volume_id]
    try:
        data = run_oci(args, profile).get("data", {})
        return data.get("size-in-gbs")
    except OciError:
        return None


def existing_volume_names(kind, compartment_id, profile="DEFAULT"):
    if kind == "boot":
        args = ["bv", "boot-volume", "list"]
    else:
        args = ["bv", "volume", "list"]
    data = run_oci(args + ["--compartment-id", compartment_id, "--all"], profile)
    return {item.get("display-name") for item in data.get("data", [])}


def create_clone(kind, source_id, compartment_id, name, profile="DEFAULT"):
    if kind == "boot":
        args = [
            "bv", "boot-volume", "create",
            "--source-boot-volume-id", source_id,
        ]
    else:
        args = [
            "bv", "volume", "create",
            "--source-volume-id", source_id,
        ]
    args += [
        "--compartment-id", compartment_id,
        "--display-name", name,
        "--wait-for-state", "AVAILABLE",
    ]
    # retries=1: creation is never auto-retried, so a timeout cannot
    # silently duplicate a clone.
    return run_oci(args, profile, retries=1)


def truncate_name(name):
    return name[:50]


def build_plan(instances, compartment_id, prefix, profile, log):
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    suffix = f"{prefix}_{stamp}"
    plan = []
    for instance in instances:
        boot_id = find_boot_volume(instance, compartment_id, profile)
        block_ids = find_block_volumes(instance, compartment_id, profile)
        if not boot_id and not block_ids:
            log(f"[{instance['name']}] Nothing to clone. Skipping.")
            continue
        if boot_id:
            plan.append({
                "kind": "boot",
                "instance": instance["name"],
                "state": instance["state"],
                "source_id": boot_id,
                "name": truncate_name(f"BOOT_{instance['name']}_{suffix}"),
                "size_gb": volume_size_gb("boot", boot_id, profile),
            })
        for index, block_id in enumerate(block_ids, start=1):
            plan.append({
                "kind": "block",
                "instance": instance["name"],
                "state": instance["state"],
                "source_id": block_id,
                "name": truncate_name(
                    f"BLOCK_{instance['name']}_{suffix}_{index}"),
                "size_gb": volume_size_gb("block", block_id, profile),
            })
        log(f"[{instance['name']}] boot: {'yes' if boot_id else 'no'}, "
            f"block volumes: {len(block_ids)}")
    return plan


# --------------------------------------------------------------------- GUI

class CloneGui(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("OCI Volume Clone")
        self.geometry("860x680")
        self.minsize(760, 560)

        self.profile = tk.StringVar(value=os.environ.get("OCI_PROFILE", "DEFAULT"))
        self.prefix = tk.StringVar(value="CLONE")
        self.confirm = tk.BooleanVar(value=False)
        self.compartments = []
        self.instances = []
        self.plan = []
        self.current_compartment = None
        self.events = queue.Queue()

        self._build_layout()
        self.after(100, self._drain_events)
        self.log("Ready. Load compartments to start (dry-run by default).")

    # -- layout ---------------------------------------------------------

    def _build_layout(self):
        top = ttk.Frame(self, padding=10)
        top.pack(fill="x")
        ttk.Label(top, text="Profile:").pack(side="left")
        ttk.Entry(top, textvariable=self.profile, width=14).pack(
            side="left", padx=(4, 12))
        ttk.Label(top, text="Clone prefix:").pack(side="left")
        ttk.Entry(top, textvariable=self.prefix, width=16).pack(
            side="left", padx=(4, 12))
        self.btn_compartments = ttk.Button(
            top, text="1. Load compartments", command=self.load_compartments)
        self.btn_compartments.pack(side="left")

        middle = ttk.Frame(self, padding=(10, 0, 10, 0))
        middle.pack(fill="both", expand=True)
        middle.columnconfigure(0, weight=1)
        middle.columnconfigure(1, weight=1)
        middle.rowconfigure(1, weight=1)

        ttk.Label(middle, text="Compartment").grid(
            row=0, column=0, sticky="w")
        ttk.Label(middle, text="Instances (Ctrl/Shift click to select several)").grid(
            row=0, column=1, sticky="w", padx=(10, 0))

        self.compartment_list = tk.Listbox(middle, exportselection=False)
        self.compartment_list.grid(row=1, column=0, sticky="nsew")
        self.compartment_list.bind("<<ListboxSelect>>", self.on_compartment)

        self.instance_list = tk.Listbox(
            middle, selectmode="extended", exportselection=False)
        self.instance_list.grid(row=1, column=1, sticky="nsew", padx=(10, 0))

        actions = ttk.Frame(self, padding=10)
        actions.pack(fill="x")
        self.btn_plan = ttk.Button(
            actions, text="2. Build clone plan", command=self.build_plan_clicked,
            state="disabled")
        self.btn_plan.pack(side="left")
        ttk.Checkbutton(
            actions,
            text="I reviewed the plan and want to create the clones",
            variable=self.confirm,
            command=self.refresh_execute_state,
        ).pack(side="left", padx=14)
        self.btn_execute = ttk.Button(
            actions, text="3. Execute clones", command=self.execute_clicked,
            state="disabled")
        self.btn_execute.pack(side="left")

        ttk.Label(self, text="Plan and log").pack(anchor="w", padx=10)
        self.log_text = tk.Text(self, height=16, wrap="word", state="disabled")
        self.log_text.pack(fill="both", expand=True, padx=10, pady=(0, 10))

    # -- helpers ----------------------------------------------------------

    def log(self, message):
        stamp = datetime.now().strftime("%H:%M:%S")
        self.log_text.configure(state="normal")
        self.log_text.insert("end", f"[{stamp}] {message}\n")
        self.log_text.see("end")
        self.log_text.configure(state="disabled")

    def run_background(self, work, done):
        """Run work() in a thread; done(result, error) runs on the UI thread."""
        def target():
            try:
                self.events.put((done, work(), None))
            except Exception as exc:  # surfaced to the operator, redacted below
                self.events.put((done, None, exc))
        threading.Thread(target=target, daemon=True).start()

    def _drain_events(self):
        try:
            while True:
                done, result, error = self.events.get_nowait()
                done(result, error)
        except queue.Empty:
            pass
        self.after(100, self._drain_events)

    def set_busy(self, busy):
        state = "disabled" if busy else "normal"
        self.btn_compartments.configure(state=state)
        if not busy:
            self.refresh_execute_state()
            self.btn_plan.configure(
                state="normal" if self.instances else "disabled")
        else:
            self.btn_plan.configure(state="disabled")
            self.btn_execute.configure(state="disabled")

    def refresh_execute_state(self):
        ready = bool(self.plan) and self.confirm.get()
        self.btn_execute.configure(state="normal" if ready else "disabled")

    @staticmethod
    def safe_error(exc):
        text = str(exc)
        # Never surface OCIDs in the UI.
        import re
        return re.sub(r"ocid1\.[A-Za-z0-9._-]+", "[redacted]", text)

    # -- actions ----------------------------------------------------------

    def load_compartments(self):
        tenancy = read_tenancy_ocid(self.profile.get().strip() or "DEFAULT")
        if not tenancy:
            messagebox.showerror(
                "Tenancy not found",
                "Set TENANCY_OCID or configure the tenancy entry in "
                "~/.oci/config for the selected profile.")
            return
        self.set_busy(True)
        self.log("Loading compartments...")
        profile = self.profile.get().strip() or "DEFAULT"
        self.run_background(
            lambda: list_compartments(tenancy, profile),
            self._compartments_loaded)

    def _compartments_loaded(self, result, error):
        self.set_busy(False)
        if error:
            self.log(f"ERROR loading compartments: {self.safe_error(error)}")
            return
        self.compartments = result
        self.compartment_list.delete(0, "end")
        for compartment in self.compartments:
            self.compartment_list.insert("end", compartment["name"])
        self.log(f"{len(self.compartments)} compartment(s) loaded. "
                 "Pick one to load its instances.")

    def on_compartment(self, _event):
        selection = self.compartment_list.curselection()
        if not selection:
            return
        self.current_compartment = self.compartments[selection[0]]
        self.plan = []
        self.confirm.set(False)
        self.refresh_execute_state()
        self.set_busy(True)
        self.log(f"Loading instances in {self.current_compartment['name']}...")
        profile = self.profile.get().strip() or "DEFAULT"
        compartment_id = self.current_compartment["id"]
        self.run_background(
            lambda: list_instances(compartment_id, profile),
            self._instances_loaded)

    def _instances_loaded(self, result, error):
        self.set_busy(False)
        if error:
            self.log(f"ERROR loading instances: {self.safe_error(error)}")
            return
        self.instances = result
        self.instance_list.delete(0, "end")
        for instance in self.instances:
            self.instance_list.insert(
                "end", f"{instance['name']}  [{instance['state']}]")
        self.btn_plan.configure(
            state="normal" if self.instances else "disabled")
        self.log(f"{len(self.instances)} instance(s) loaded. "
                 "Select one or more, then build the plan.")

    def build_plan_clicked(self):
        selection = self.instance_list.curselection()
        if not selection:
            messagebox.showinfo("No instance selected",
                                "Select at least one instance first.")
            return
        prefix = self.prefix.get().strip() or "CLONE"
        if not all(ch.isalnum() or ch in "-_" for ch in prefix):
            messagebox.showerror(
                "Invalid prefix",
                "Use only letters, numbers, '-' or '_' in the clone prefix.")
            return
        chosen = [self.instances[i] for i in selection]
        self.plan = []
        self.confirm.set(False)
        self.refresh_execute_state()
        self.set_busy(True)
        self.log(f"Building plan for {len(chosen)} instance(s)...")
        profile = self.profile.get().strip() or "DEFAULT"
        compartment_id = self.current_compartment["id"]
        messages = []
        self.run_background(
            lambda: build_plan(chosen, compartment_id, prefix, profile,
                               messages.append),
            lambda result, error: self._plan_built(result, error, messages))

    def _plan_built(self, result, error, messages):
        self.set_busy(False)
        for message in messages:
            self.log(message)
        if error:
            self.log(f"ERROR building plan: {self.safe_error(error)}")
            return
        self.plan = result
        if not self.plan:
            self.log("Nothing to clone for the selected instance(s).")
            return
        total = sum(item["size_gb"] or 0 for item in self.plan)
        current = None
        self.log(f"Consolidated plan in {self.current_compartment['name']}:")
        for item in self.plan:
            if item["instance"] != current:
                current = item["instance"]
                self.log(f"  Instance {current} [{item['state']}]")
                if item["state"] == "RUNNING":
                    self.log("    WARNING: RUNNING instance - clones are "
                             "crash-consistent.")
            size = item["size_gb"] if item["size_gb"] is not None else "?"
            self.log(f"    {item['kind']} -> {item['name']} ({size} GB)")
        self.log(f"  Total: {len(self.plan)} clone(s), {total} GB "
                 "(storage cost applies while clones exist)")
        self.log("Review the plan, tick the confirmation box, then execute.")
        self.refresh_execute_state()

    def execute_clicked(self):
        total = sum(item["size_gb"] or 0 for item in self.plan)
        answer = messagebox.askyesno(
            "Create clones?",
            f"Create {len(self.plan)} clone(s), {total} GB total, in "
            f"{self.current_compartment['name']}?\n\n"
            "This creates real volumes and storage cost applies.")
        if not answer:
            self.log("Execution cancelled by operator.")
            return
        self.set_busy(True)
        profile = self.profile.get().strip() or "DEFAULT"
        compartment_id = self.current_compartment["id"]
        plan = list(self.plan)
        messages = []

        def work():
            existing = {
                "boot": existing_volume_names("boot", compartment_id, profile),
                "block": existing_volume_names("block", compartment_id, profile),
            }
            created = skipped = failed = 0
            for item in plan:
                if item["name"] in existing[item["kind"]]:
                    messages.append(
                        f"Skipping {item['name']}: name already exists.")
                    skipped += 1
                    continue
                messages.append(f"Creating {item['kind']} clone: {item['name']}")
                try:
                    create_clone(item["kind"], item["source_id"],
                                 compartment_id, item["name"], profile)
                    messages.append(f"Created: {item['name']}")
                    created += 1
                except OciError as exc:
                    messages.append(
                        f"ERROR creating {item['name']}: {self.safe_error(exc)}")
                    failed += 1
            return created, skipped, failed

        self.run_background(
            work,
            lambda result, error: self._executed(result, error, messages))

    def _executed(self, result, error, messages):
        self.set_busy(False)
        for message in messages:
            self.log(message)
        if error:
            self.log(f"ERROR during execution: {self.safe_error(error)}")
            return
        created, skipped, failed = result
        self.log(f"Done. Created: {created}, skipped: {skipped}, "
                 f"failed: {failed}.")
        self.confirm.set(False)
        self.plan = []
        self.refresh_execute_state()


if __name__ == "__main__":
    if sys.version_info < (3, 10):
        print("Python 3.10+ is required.")
        sys.exit(1)
    CloneGui().mainloop()
