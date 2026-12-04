# =====================================================================
# System Context view (starting point - container/component views are
# added back in as the model grows past a single software system).
# =====================================================================

systemContext seaplane "SystemContext" "People and external systems around ROSA Seaplane." {
    include *
    # Konflux and Seaplane's Argo CD components both point to the image registries.
    # Include Konflux explicitly to show both relationships.
    include konflux
    # slack is reached only via central (its pipeline-failure notifier), not from seaplane, so pull it in explicitly too
    include slack
    autolayout lr 200 70
}
