#!/bin/bash
# Post Kubernetes setup tasks
set -e
# Taints to allow scheduling pods only on worker nodes
kubectl taint nodes cp1 node-role.kubernetes.io/control-plane=:NoSchedule --overwrite
kubectl taint nodes cp2 node-role.kubernetes.io/control-plane=:NoSchedule --overwrite
kubectl taint nodes cp3 node-role.kubernetes.io/control-plane=:NoSchedule --overwrite
