# =====================================================================
# System Context view (starting point - container/component views are
# added back in as the model grows past a single software system).
# =====================================================================

systemContext seaplane "SystemContext" "People and external systems around ROSA Seaplane." {
    include *
    # konflux is transitively related (konflux -> registries -> seaplane), not a direct neighbour of seaplane, so pull it in explicitly
    include konflux
    # slack is reached only via central (its pipeline-failure notifier), not from seaplane, so pull it in explicitly too
    include slack
    autolayout lr 200 70
}
