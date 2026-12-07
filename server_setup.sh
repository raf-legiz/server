#!/bin/bash

echo "===== SERVER STATUS ====="
echo ""

echo "Hostname:"
hostname
echo ""

echo "Uptime:"
uptime -p
echo ""

echo "CPU Load:"
uptime | awk -F'load average:' '{print $2}'
echo ""

echo "Memory:"
free -h
echo ""

echo "Disk Usage:"
df -h /
echo ""

DISK=$(df / | awk 'NR==2 {print $5}' | sed 's/%//')

if [ "$DISK" -gt 80 ]; then
    echo "WARNING: Disk usage above 80%!"
else
    echo "Disk usage OK."
fi

echo ""
echo "Top 5 processes by RAM:"
ps aux --sort=-%mem | head -6

echo ""
echo "===== DONE ====="
