# enable_zoa put count on module.zoa_lambda again. #853 had removed its count
# (module.zoa_lambda[0] -> module.zoa_lambda); this block is the reverse, so state
# addresses are renamed without destroy/create in AWS. States still at
# module.zoa_lambda[0] already match; Terraform rejects keeping both (cycle).
moved {
  from = module.zoa_lambda
  to   = module.zoa_lambda[0]
}
