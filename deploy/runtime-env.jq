# Accept only the literal memory flags rendered from operator.runtime_memory.
# Diagnostics print the setting name only.
def runtime_memory_env($container):
  (.valueFrom == null) and (.value | type == "string") and (
    (.name == "JDK_JAVA_OPTIONS" and ($container | test("^(kernel|eventbus[0-9]+|stratum-[a-z0-9-]+)$"))
      and (.value | test("^-Xmx[1-9][0-9]*m( -Xms[1-9][0-9]*m)? -XX:[+]UseContainerSupport\\z"))) or
    (.name == "GOMEMLIMIT" and ($container | test("^(redo|blobstore[0-9]*)$"))
      and (.value | test("^[1-9][0-9]*MiB\\z")))
  );
