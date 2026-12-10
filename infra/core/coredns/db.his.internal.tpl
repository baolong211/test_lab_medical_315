$TTL 10
@   IN  SOA ns1.his.internal. admin.his.internal. (
        2026121001 ; Serial
        10         ; Refresh
        5          ; Retry
        60         ; Expire
        10 )       ; Minimum TTL

@       IN  NS  ns1.his.internal.
ns1     IN  A   172.16.10.53

; Tên miền chính tự động trỏ VIP Site A (đổi sang 172.16.110.100 khi chuyển DR sang Site B)
@       IN  A   172.16.10.100
dev     IN  A   172.16.10.100
qc      IN  A   172.16.10.100
stag    IN  A   172.16.10.100
site-a  IN  A   172.16.10.100
site-b  IN  A   172.16.110.100
step-ca IN  A   172.16.40.10
