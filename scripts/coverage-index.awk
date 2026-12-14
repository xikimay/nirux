BEGIN { FS = "[:,]" }
/^SF:/ {
    file = $2
    sub(/.*\/Sources\//, "Sources/", file)
    path = $2
    root = ENVIRON["GITHUB_WORKSPACE"] "/"
    if (index(path, root) == 1) path = substr(path, length(root) + 1)
}
/^DA:/ && $3 > 0 {
    if (!seen[file]++) print file, class
    # LLVM can export negative counter differences as unsigned 64-bit values.
    if ($3 < 2^63 && $3 > hits[path]) {
        hits[path] = $3
        line[path] = $2
    }
}
END {
    for (path in hits) print hits[path], line[path], class, path > counts
}
