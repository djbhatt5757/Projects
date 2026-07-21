import json
import urllib.request
import urllib.parse
import csv
import getpass
import re
from concurrent.futures import ThreadPoolExecutor, as_completed

# Try importing paramiko for secure remote terminal execution
try:
    import paramiko
except ImportError:
    print("[!] Error: 'paramiko' library is missing. Install it using 'pip install paramiko'")
    exit(1)

# ---------------------------------------------------------
# GLOBAL SPECIFICATIONS
# ---------------------------------------------------------
TARGET_RELEASES = ["ESXi 9.0", "ESXi 9.1"]
HOSTS_FILE = "esxi_hosts.txt"  # A flat text file with one IP/FQDN per line

def get_target_hosts():
    """Reads target host IPs or FQDNs from a local configuration file."""
    try:
        with open(HOSTS_FILE, "r") as f:
            hosts = [line.strip() for line in f if line.strip() and not line.strip().startswith("#")]
        if not hosts:
            raise ValueError("File is empty.")
        return hosts
    except FileNotFoundError:
        # Fallback dummy file creation to prevent immediate breakage
        print(f"[*] Creating a template target list file: '{HOSTS_FILE}'")
        with open(HOSTS_FILE, "w") as f:
            f.write("# Enter your ESXi IP addresses or FQDNs below (One per line)\n192.168.10.51\n192.168.10.52\n")
        print(f"[!] Please populate '{HOSTS_FILE}' with your infrastructure IPs and run again.")
        exit(0)

def fetch_vsan_hcl():
    """Fetches the official monolithic vSAN HCL feed."""
    url = "https://broadcom.com"
    print(f"[*] Pulling live vSAN HCL Database from: {url}")
    try:
        req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
        with urllib.request.urlopen(req, timeout=30) as response:
            return json.loads(response.read().decode('utf-8'))
    except Exception as e:
        print(f"[!] Error pulling structural vSAN catalog: {e}. Proceeding without vSAN validation.")
        return None

def query_bcg_io_api(vid, did, svid, ssid):
    """Queries the programmatic backend API of the Broadcom Compatibility Guide."""
    base_url = "https://broadcom.com"
    params = {"program": "io", "persona": "live", "vid": vid, "did": did, "subvid": svid, "subdid": ssid}
    url = f"{base_url}?{urllib.parse.urlencode(params)}"
    try:
        req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
        with urllib.request.urlopen(req, timeout=10) as response:
            return json.loads(response.read().decode('utf-8'))
    except Exception:
        return []

def validate_vsan_component(vid, did, hcl_data):
    """Validates storage engine components vs Broadcom vSAN JSON signatures."""
    if not hcl_data:
        return {"status": "UNKNOWN", "notes": "No baseline vSAN data stream"}
    for item in hcl_data.get("data", []):
        if item.get("vendor_id", "").lower() == vid.lower() and item.get("device_id", "").lower() == did.lower():
            if any(rel in item.get("releases", []) for rel in TARGET_RELEASES):
                return {"status": "COMPATIBLE", "notes": f"vSAN Certified: {item.get('model', 'Yes')}"}
    return {"status": "NOT_SUPPORTED", "notes": "Missing from VCF 9 vSAN profile"}

def discover_host_hardware(host, password):
    """Logs into an individual ESXi host via SSH to query live driver, firmware, and PCI profiles."""
    discovered_devices = []
    ssh = paramiko.SSHClient()
    ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    
    print(f"[*] Connection initiated to host target: {host}")
    try:
        ssh.connect(host, username="root", password=password, timeout=15)
        
        # Query active system operational devices
        # This native esxcli command returns clean columns of description, VID, DID, SVID, SSID, and drivers
        cmd = "esxcli hardware pci list"
        stdin, stdout, stderr = ssh.exec_command(cmd)
        output = stdout.read().decode('utf-8')
        
        # Regex chunking to parse structured block blocks returned by esxcli hardware pci list
        device_blocks = output.split("\n\n")
        for block in device_blocks:
            if not block.strip():
                continue
            
            # Simple metadata maps extracted out of block chunks
            vid = re.search(r"Vendor ID:\s+(0x[0-9a-fA-F]+|[0-9a-fA-F]+)", block)
            did = re.search(r"Device ID:\s+(0x[0-9a-fA-F]+|[0-9a-fA-F]+)", block)
            svid = re.search(r"Sub-Vendor ID:\s+(0x[0-9a-fA-F]+|[0-9a-fA-F]+)", block)
            ssid = re.search(r"Sub-Device ID:\s+(0x[0-9a-fA-F]+|[0-9a-fA-F]+)", block)
            name = re.search(r"Device Name:\s+(.*)", block)
            driver = re.search(r"Module Name:\s+(.*)", block)
            cls = re.search(r"Class Name:\s+(.*)", block)
            
            if vid and did:
                # Standardise formats to remove "0x" and normalize casing for API integration
                clean_vid = vid.group(1).replace("0x", "").zfill(4).lower()
                clean_did = did.group(1).replace("0x", "").zfill(4).lower()
                clean_svid = svid.group(1).replace("0x", "").zfill(4).lower() if svid else "0000"
                clean_ssid = ssid.group(1).replace("0x", "").zfill(4).lower() if ssid else "0000"
                
                dev_type = "UNKNOWN"
                class_str = cls.group(1).lower() if cls else ""
                if "ethernet" in class_str or "network" in class_str:
                    dev_type = "NIC"
                elif "storage" in class_str or "raid" in class_str or "scsi" in class_str or "sas" in class_str:
                    dev_type = "STORAGE_CONTROLLER"
                
                # Filter scope down specifically to key system components to skip unnecessary visual clutter (PCI bridges, USB buses, etc)
                if dev_type in ["NIC", "STORAGE_CONTROLLER"]:
                    discovered_devices.append({
                        "host": host,
                        "device_name": name.group(1).strip() if name else "Unknown Device Signature",
                        "type": dev_type,
                        "vid": clean_vid,
                        "did": clean_did,
                        "svid": clean_svid,
                        "ssid": clean_ssid,
                        "current_driver": driver.group(1).strip() if driver else "None Loaded"
                    })
        ssh.close()
        print(f"[+] Successfully audited total of {len(discovered_devices)} core devices on host: {host}")
        return discovered_devices
    except Exception as e:
        print(f"[!] Critical SSH execution fault on host system '{host}': {e}")
        return []

def process_device_compatibility(device, vsan_hcl_data):
    """Cross-analyzes local device telemetry with remote Broadcom matrices."""
    bcg_results = query_bcg_io_api(device['vid'], device['did'], device['svid'], device['ssid'])
    io_compatible = False
    edp_supported = "N/A" if device['type'] != "NIC" else "No"
    target_firmware = "Not Found"
    target_driver = "Not Found"
    details_list = []
    
    if bcg_results:
        for row in bcg_results.get("data", []):
            rel_version = row.get("product_release_version", "")
            if any(target in rel_version for target in TARGET_RELEASES):
                io_compatible = True
                target_firmware = row.get("min_firmware", "N/A")
                target_driver = row.get("driver_name", "N/A")
                
                if device['type'] == "NIC":
                    features = str(row.get("supported_features", "")).lower()
                    if any(kw in features for kw in ["enhanced datapath", "edp", "ens"]):
                        edp_supported = "Yes"
                        
    bcg_status = "PASSED" if io_compatible else "FAILED"
    if not io_compatible:
        details_list.append("No native matching VCF 9 structural baseline returned by Broadcom I/O API.")
        
    vsan_status = "N/A"
    if device['type'] == "STORAGE_CONTROLLER":
        v_res = validate_vsan_component(device['vid'], device['did'], vsan_hcl_data)
        vsan_status = v_res["status"]
        details_list.append(v_res["notes"])
        
    return {
        "host": device["host"],
        "device_name": device["device_name"],
        "type": device["type"],
        "pci_sig": f"{device['vid']}:{device['did']}:{device['svid']}:{device['ssid']}",
        "current_driver": device["current_driver"],
        "bcg_status": bcg_status,
        "edp_supported": edp_supported,
        "target_driver": target_driver,
        "target_firmware": target_firmware,
        "vsan_status": vsan_status,
        "details": " | ".join(details_list) if details_list else "Device signatures matched perfectly."
    }

# ---------------------------------------------------------
# EXPORT GENERATION PARSERS
# ---------------------------------------------------------
def write_csv(report_data, filename="vcf_9_cluster_hcl_report.csv"):
    headers = ["Host IP", "Device Name", "Type", "PCI Signature (V:D:SV:SS)", "Current Running Driver", "BCG Status", "EDP Supported", "Target Min Driver", "Target Min Firmware", "vSAN Status", "Details / Notes"]
    with open(filename, mode='w', newline='', encoding='utf-8') as f:
        writer = csv.writer(f)
        writer.writerow(headers)
        for r in report_data:
            writer.writerow([r["host"], r["device_name"], r["type"], r["pci_sig"], r["current_driver"], r["bcg_status"], r["edp_supported"], r["target_driver"], r["target_firmware"], r["vsan_status"], r["details"]])
    print(f"[+] Consolidated Multi-Host CSV Report Exported to: '{filename}'")

def write_html(report_data, filename="vcf_9_cluster_hcl_report.html"):
    html_content = """<!DOCTYPE html>
<html>
<head>
    <title>Multi-Host VCF 9.x HCL Cluster Validation</title>
    <style>
