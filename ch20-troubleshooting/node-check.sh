# Node Debugging Pod 안에서 chroot /host로 실행한다: kubectl debug node/... -- chroot /host sh -c "P=<Pod>; $(cat node-check.sh)"
# Pod P의 api Container(끝난 것 포함)와 kubelet이 그 Pod에 기록한 재시작 대기 시간을 본다
crictl ps -a --name '^api$' | awk -v p="$P" 'NR > 1 && $(NF-1) == p {
  printf "%s  %-8s attempt=%s\n", $1, $(NF-5), $(NF-3)}'
journalctl -u kubelet --since -10min --no-pager | grep "pod=$P" \
  | grep -o 'back-off [0-9a-z]* restarting failed container=api' | uniq -c
