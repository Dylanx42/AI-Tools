from pathlib import Path
from unittest import TestCase

from racktool.gui.session import GuiSession
from racktool.models.domain import Device, Placement, Rack
from racktool.models.project import RackProject


class TestGuiNaturalSort(TestCase):
    def test_circled_digit_stays_text_across_device_pages(self) -> None:
        project = RackProject(
            "test", None, None, None, None,
            devices=[Device("d1", "①"), Device("d2", "1")],
        )
        session = GuiSession(Path("合成.xlsx"), Path("合成.sqlite"), project)

        first, total = session.device_page(sort_by="name", limit=1)
        second, second_total = session.device_page(sort_by="name", offset=1, limit=1)

        self.assertEqual((total, second_total), (2, 2))
        self.assertEqual([row["primary_label"] for row in first], ["1"])
        self.assertEqual([row["primary_label"] for row in second], ["①"])

    def test_superscript_after_decimal_rack_number_stays_text(self) -> None:
        project = RackProject(
            "test", None, None, None, None,
            racks=[Rack("a", "机柜10²", 42), Rack("b", "机柜２²", 42), Rack("c", "机柜2²", 42)],
        )
        session = GuiSession(Path("合成.xlsx"), Path("合成.sqlite"), project)

        rows = session.rack_rows(sort_by="name")

        self.assertEqual([row["rack_name"] for row in rows], ["机柜２²", "机柜2²", "机柜10²"])

    def test_long_mixed_script_numbers_keep_source_order_across_pages(self) -> None:
        names = ["A" + "9" * 5000, "A" + "０" * 5000 + "٢", "A2", "A10", "A0"]
        project = RackProject(
            "test", None, None, None, None,
            devices=[Device(f"d{i}", name) for i, name in enumerate(names)],
        )
        session = GuiSession(Path("合成.xlsx"), Path("合成.sqlite"), project)

        pages = [
            session.device_page(sort_by="name", limit=2, offset=offset)
            for offset in (0, 2, 4)
        ]

        self.assertEqual([count for _, count in pages], [5, 5, 5])
        self.assertEqual(
            [row["primary_label"] for rows, _ in pages for row in rows],
            [names[i] for i in (4, 1, 2, 3, 0)],
        )

    def test_equal_occupancy_uses_natural_rack_name(self) -> None:
        project = RackProject(
            "test", None, None, None, None,
            racks=[Rack("a", "机柜10", 42), Rack("b", "机柜２", 42), Rack("c", "机柜②", 42)],
        )
        session = GuiSession(Path("合成.xlsx"), Path("合成.sqlite"), project)

        rows = session.rack_rows(sort_by="occupancy")

        self.assertEqual([row["rack_name"] for row in rows], ["机柜２", "机柜10", "机柜②"])

    def test_device_rack_sort_uses_descending_u_for_equivalent_numbers(self) -> None:
        project = RackProject(
            "test", None, None, None, None,
            racks=[Rack("a", "R10", 42), Rack("b", "R２", 42), Rack("c", "R02", 42)],
            devices=[Device("a1", "甲"), Device("b1", "乙"), Device("c1", "丙")],
            placements=[
                Placement("p1", "a1", "a", 40, 40),
                Placement("p2", "b1", "b", 3, 3),
                Placement("p3", "c1", "c", 11, 12),
            ],
        )
        session = GuiSession(Path("合成.xlsx"), Path("合成.sqlite"), project)

        rows, total = session.device_page(sort_by="rack-u")

        self.assertEqual(total, 3)
        self.assertEqual([row["primary_label"] for row in rows], ["丙", "乙", "甲"])
