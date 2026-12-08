// Jsonnet comment — with an em dash
{
  apiVersion: 'v1',
  kind: 'ConfigMap',
  metadata: {
    name: 'app-jsonnet',
    annotations: { description: 'Rate limit — per minute' },
  },
}
