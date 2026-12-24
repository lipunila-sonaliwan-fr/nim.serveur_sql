-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
select v as Saisie, isnumeric(v) as IsNumeric,
       try_convert(int, v) as EnEntier, try_convert(decimal(10,2), v) as EnDecimal
from (values ('42'), ('$'), ('1e5'), ('.'), ('12.50'), ('abc')) x(v);
GO
