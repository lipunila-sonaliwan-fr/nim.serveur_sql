-- SPDX-License-Identifier: AGPL-3.0-only
use Boutique;
GO
declare @t sysname, @n int, @s nvarchar(300);
declare x cursor local fast_forward for
    select name from sys.tables where name in ('Client', 'Produit') order by name;
open x;
fetch next from x into @t;
while @@fetch_status = 0
begin
    set @s = N'select @n = count(*) from dbo.' + quotename(@t);
    exec sp_executesql @s, N'@n int output', @n = @n output;
    print @t + ' : ' + cast(@n as varchar(10)) + ' lignes';
    fetch next from x into @t;
end;
close x; deallocate x;
GO
