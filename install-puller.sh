#!/data/data/com.termux/files/usr/bin/bash
# RANR Phoenix puller - one-time installer (run in Termux on the phone).
# Additive only: creates ~/puller, downloads puller.sh from the staging repo,
# registers a termux-job-scheduler job (9104, every 15 min, persisted), then
# runs the puller once immediately. It does NOT touch Home Assistant,
# Zigbee2MQTT, Mosquitto, Matterbridge, the keeper, or the supervisor.
# Undo: termux-job-scheduler --cancel --job-id 9104 ; rm -rf ~/puller
BASE="https://raw.githubusercontent.com/raefamin88-lab/ranr-phoenix-stage/main"
mkdir -p "$HOME/puller"
echo "Downloading the puller..."
curl -fsSL "$BASE/puller.sh" -o "$HOME/puller/puller.sh" || { echo "DOWNLOAD FAILED - check the phone's internet and run the command again"; exit 1; }
chmod +x "$HOME/puller/puller.sh"
echo "Registering the 15-minute job..."
termux-job-scheduler --job-id 9104 -s "$HOME/puller/puller.sh" --period-ms 900000 --persisted true || echo "(job registration said no - the puller still runs once now; tell Muse)"
echo "First run starting now..."
bash "$HOME/puller/puller.sh"
echo ""
echo "DONE - puller installed and the first run has finished."
echo "You can close Termux. Muse verifies the rest from his side."
