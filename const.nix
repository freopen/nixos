{
  ports = {
    http = 80;
    https = 443;
    nginx_proxy = 8443;
    nginx_status = 8080;
    nginx_metrics = 9113;
    nginxlog_metrics = 9117;
    sat_tracker = 8081;
    chess_erdos = 3001;
    chess_erdos_metrics = 4001;
    ghost = 2368;
    immich = 2283;
    immich_machine_learning = 3003;
    immich_server_metrics = 5004;
    immich_microservices_metrics = 5005;
    immich_rclone_metrics = 5572;
  };
  ssh = {
    laptop = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKSmDAAVneedqvzs/FFe0HiqfN3MFOD53AuQTJDVpXWz freopen@bazzite";
    fd0 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG2FILUcJIZGpr/Gf9uD2QrKrcTn2t3up9JYYIl5fluM freopen@fd0";
    fv2 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMmxKcHxCtBeo1tVGM7dRhPRJUPApCdqdumk7EZI+RG1 root@fv2";
    phone = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN5PxIXYZI8n8IQxAZRT5l9s3mlQ0/JGyTv1xMg4NHnh JuiceSSH";
  };
}
