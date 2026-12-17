# How to run tests

The [Check](../.github/workflows/check.yml) workflow runs these scripts for every pull request. To run the
same tests locally in the Greengage 7 image:

```bash
docker run --rm -it --sysctl "kernel.sem=500 1024000 200 4096" -v .:/home/gpadmin/pg_partman ghcr.io/greengagedb/greengage/ggdb7_ubuntu:latest bash /home/gpadmin/pg_partman/ci/test_in_docker.bash
```

`ci/install.bash` installs Greengage, creates a demo cluster, installs [pgTAP](https://pgtap.org/) with
`pg_prove`, and builds pg_partman. `ci/test.bash` then runs the test groups below. The setup each group needs
is described in [greengage_notes.md](../doc/greengage_notes.md).

| Group            | Tests                                                                  |
|------------------|------------------------------------------------------------------------|
| `main`           | `test/*.sql`                                                           |
| `ggdb`           | `test/test_ggdb/*.sql`                                                 |
| `no_search_path` | `test/test_no_search_path/*.sql`                                       |
| `tablespace`     | `test/test_tablespace/*.sql`                                           |
| `procedure`      | `test/test_procedure/*.sql`, with the calls required between the parts |
| `nonsuperuser`   | `test/test_nonsuperuser/*.sql`                                         |
| `bgw`            | `test/test_bgw/*.sql`                                                  |

The tests in `test/test_manual`, `test/test_pg17plus`, and `test/not_working_yet` are not run.

To run only some of the groups, pass their names:

```bash
docker run --rm -it --sysctl "kernel.sem=500 1024000 200 4096" -v .:/home/gpadmin/pg_partman ghcr.io/greengagedb/greengage/ggdb7_ubuntu:latest bash /home/gpadmin/pg_partman/ci/test_in_docker.bash main ggdb
```

The full `pg_prove` output of each group is saved to `/logs/<group>.log` in the container.
