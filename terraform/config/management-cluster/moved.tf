# HyperShift conformance mode (local.rc_integrations) put count on the modules that
# talk to the RC. These blocks rename existing state addresses (X -> X[0]) without
# destroy/create in AWS.
#
# module.zoa_lambda: #853 removed its count (module.zoa_lambda[0] -> module.zoa_lambda);
# that block is replaced by the reverse below. States still at module.zoa_lambda[0]
# already match the new address; Terraform rejects keeping both (cycle).
moved {
  from = module.zoa_lambda
  to   = module.zoa_lambda[0]
}

moved {
  from = module.prometheus_remote_write
  to   = module.prometheus_remote_write[0]
}

moved {
  from = module.loki_log_forwarder
  to   = module.loki_log_forwarder[0]
}

moved {
  from = module.cloudwatch_exporter
  to   = module.cloudwatch_exporter[0]
}

moved {
  from = module.grafana_cloudwatch_logs
  to   = module.grafana_cloudwatch_logs[0]
}

moved {
  from = module.kube_applier
  to   = module.kube_applier[0]
}

