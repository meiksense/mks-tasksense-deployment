{{/*
The pod spec shared by the nightly backup CronJob and the pre-upgrade dump Job.
Call with (dict "root" $ "hook" bool "kind" "nightly|pre-upgrade" "prefix" "<file prefix>").

It mounts the backups claim and /certs (DATABASE_URL may name
sslrootcert=/certs/…) — never the data volume. It reads only DATABASE_URL from
the Secret (secretKeyRef), not the whole configuration.
*/}}
{{- define "tasksense.dumpPodSpec" -}}
{{- $root := .root -}}
{{- $hook := eq (toString .hook) "true" -}}
restartPolicy: Never
serviceAccountName: {{ ternary (include "tasksense.hookServiceAccountName" $root) (include "tasksense.serviceAccountName" $root) $hook }}
automountServiceAccountToken: false
enableServiceLinks: false
{{- include "tasksense.imagePullSecrets" (dict "root" $root "hook" $hook) }}
{{- include "tasksense.backupPodSecurityContext" $root | nindent 0 }}
containers:
  - name: pg-dump
    image: {{ include "tasksense.backupImage" $root }}
    imagePullPolicy: {{ $root.Values.backup.image.pullPolicy | default "IfNotPresent" }}
    command:
      - /bin/sh
      - -c
      - |
        {{- include "tasksense.dumpScript" $root | nindent 8 }}
    {{- include "tasksense.containerSecurityContext" $root | nindent 4 }}
    env: {{- include "tasksense.dumpEnv" (dict "root" $root "hook" $hook "kind" .kind "prefix" .prefix) | nindent 6 }}
    resources: {{- toYaml $root.Values.backup.resources | nindent 6 }}
    volumeMounts:
      - name: backups
        mountPath: /backups
      - name: tmp
        mountPath: /tmp
      {{- include "tasksense.certsMount" $root | nindent 6 }}
volumes:
  - name: backups
    persistentVolumeClaim:
      claimName: {{ include "tasksense.backupClaimName" $root }}
  - name: tmp
    emptyDir:
      sizeLimit: 64Mi
  {{- include "tasksense.certsVolume" (dict "root" $root "hook" $hook) | nindent 2 }}
{{- with $root.Values.backup.nodeSelector }}
nodeSelector: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.backup.tolerations }}
tolerations: {{- toYaml . | nindent 2 }}
{{- end }}
{{- with $root.Values.backup.affinity }}
affinity: {{- toYaml . | nindent 2 }}
{{- end }}
{{- end -}}
