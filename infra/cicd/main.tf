# Hệ thống CI/CD 4 môi trường (GitLab CE tối ưu RAM cho WSL2 + GitLab Runner trong vùng Quản trị)

data "docker_network" "a_mgmt" {
  name = "net-a-mgmt"
}

resource "docker_volume" "gitlab_config" {
  name = "his_gitlab_config"
}

resource "docker_volume" "gitlab_logs" {
  name = "his_gitlab_logs"
}

resource "docker_volume" "gitlab_data" {
  name = "his_gitlab_data"
}

resource "docker_volume" "gitlab_runner_config" {
  name = "his_gitlab_runner_config"
}

resource "docker_container" "gitlab" {
  name     = "his-gitlab-a"
  image    = "gitlab/gitlab-ce:17.8.5-ce.0"
  hostname = "gitlab.his.internal"
  restart  = "unless-stopped"
  shm_size = 256

  env = [
    "GITLAB_OMNIBUS_CONFIG=external_url 'http://172.16.40.80:8088'; gitlab_rails['gitlab_shell_ssh_port'] = 2222; puma['worker_processes'] = 2; puma['min_threads'] = 1; puma['max_threads'] = 4; sidekiq['concurrency'] = 5; postgresql['shared_buffers'] = '128MB'; postgresql['max_worker_processes'] = 2; prometheus_monitoring['enable'] = false; alertmanager['enable'] = false; gitlab_kas['enable'] = false; gitlab_pages['enable'] = false; registry['enable'] = false; gitlab_rails['usage_ping_enabled'] = false; gitlab_rails['monitoring_whitelist'] = ['127.0.0.0/8', '172.16.40.0/24']; gitlab_rails['initial_root_password'] = '${var.gitlab_root_pass}';"
  ]

  ports {
    internal = 8088
    external = 8088
    ip       = "127.0.0.1"
  }

  mounts {
    target = "/etc/gitlab"
    source = docker_volume.gitlab_config.name
    type   = "volume"
  }

  mounts {
    target = "/var/log/gitlab"
    source = docker_volume.gitlab_logs.name
    type   = "volume"
  }

  mounts {
    target = "/var/opt/gitlab"
    source = docker_volume.gitlab_data.name
    type   = "volume"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.80"
  }
}

resource "docker_container" "gitlab_runner" {
  name       = "his-gitlab-runner-a"
  image      = "gitlab/gitlab-runner:v17.8.3"
  restart    = "unless-stopped"
  depends_on = [docker_container.gitlab]

  mounts {
    target = "/etc/gitlab-runner"
    source = docker_volume.gitlab_runner_config.name
    type   = "volume"
  }

  mounts {
    target = "/var/run/docker.sock"
    source = "/var/run/docker.sock"
    type   = "bind"
  }

  networks_advanced {
    name         = data.docker_network.a_mgmt.name
    ipv4_address = "172.16.40.81"
  }
}
