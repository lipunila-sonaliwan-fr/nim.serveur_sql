-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select a, b,
       case when a <> b then 'changé' else 'pareil ?' end as Naif,
       case when exists (select a except select b)
            then 'changé' else 'pareil' end               as Juste
from (values (1, 1), (1, 2), (1, null), (null, null)) x(a, b);
GO
