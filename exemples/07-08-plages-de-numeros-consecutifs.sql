-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select min(n) as De, max(n) as A, count(*) as Nombre
from (select n, n - row_number() over (order by n) as Suite
      from (values (1),(2),(3),(7),(8),(12)) t(n)) x
group by Suite order by De;
GO
